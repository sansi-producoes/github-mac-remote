#!/bin/bash
# setup-azure-openvpn.sh — ponta Azure do diagrama: OpenVPN server UDP/1194 + Unbound DNS local + normalização L4.
# Roda COMO ROOT na VM Azure (ex.: 40.119.97.75) após `az login` + liberação do NSG.
# Depois de rodar, o .ovpn gerado (blackbird) aponta pro RELAY da GCP, não pra
# Azure — cliente fala com 35.215.247.149:1194 e o relay chega aqui.
#
# ANTES (da sua máquina, az login feito) — abrir NSG só pro IP do relay:
#   az network nsg rule create -g <rg> --nsg-name <nsg> -n openvpn-udp1194 \
#     --priority 100 --access Allow --protocol Udp \
#     --destination-port-ranges 1194 --source-address-prefixes 35.215.247.149/32
set -euo pipefail

RELAY_IP="${RELAY_IP:-35.215.247.149}"
CLIENT_NAME="${CLIENT_NAME:-blackbird}"
ENABLE_XNU_EBPF="${ENABLE_XNU_EBPF:-true}"
OVPN_SUBNET="10.8.0.0/24"
OVPN_GW_IP="10.8.0.1"
NET_HELPER="/usr/local/sbin/azure-ovpn-net.sh"
EBPF_SRC="/usr/local/src/xnu_syn_morph.bpf.c"
EBPF_OBJ="/usr/local/lib/xnu_syn_morph.bpf.o"

EXT_IF="$(ip route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
if [ -z "$EXT_IF" ]; then
  echo "Erro: interface de saída default não encontrada." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y openvpn easy-rsa unbound iptables nftables
apt-get install -y "linux-modules-extra-$(uname -r)" >/dev/null 2>&1 || true
modprobe xt_TTL >/dev/null 2>&1 || true

# --- PKI (idempotente: não falha em reexecuções) --------------------------
if [ ! -d ~/easy-rsa ]; then
  make-cadir ~/easy-rsa
fi
cd ~/easy-rsa
if [ ! -f pki/ca.crt ]; then
  ./easyrsa init-pki
  EASYRSA_BATCH=1 ./easyrsa build-ca nopass
fi
if [ ! -f pki/issued/server.crt ]; then
  EASYRSA_BATCH=1 ./easyrsa build-server-full server nopass
fi
if [ ! -f "pki/issued/${CLIENT_NAME}.crt" ]; then
  EASYRSA_BATCH=1 ./easyrsa build-client-full "$CLIENT_NAME" nopass
fi
if [ ! -f pki/dh.pem ]; then
  EASYRSA_BATCH=1 ./easyrsa gen-dh
fi
if [ ! -f pki/ta.key ]; then
  openvpn --genkey secret pki/ta.key
fi

# Assets em /etc/openvpn (openvpn roda como nobody — nada em /root)
mkdir -p /etc/openvpn/server
cp pki/ca.crt /etc/openvpn/ca.crt
cp pki/issued/server.crt /etc/openvpn/server.crt
cp pki/private/server.key /etc/openvpn/server.key
cp pki/dh.pem /etc/openvpn/dh.pem
cp pki/ta.key /etc/openvpn/ta.key
chmod 600 /etc/openvpn/server.key

# Mantém compatibilidade com unit openvpn-server@server (/etc/openvpn/server/)
# e openvpn@server (/etc/openvpn/)
for asset in ca.crt server.crt server.key dh.pem ta.key; do
  ln -sf "/etc/openvpn/${asset}" "/etc/openvpn/server/${asset}"
done

# --- server.conf (MTU alinhado ao relay GCP + DNS local 10.8.0.1) ---------
SERVER_CONF=/etc/openvpn/server/server.conf
if ! systemctl list-unit-files | grep -q '^openvpn-server@'; then
  SERVER_CONF=/etc/openvpn/server.conf
fi

cat > "$SERVER_CONF" <<EOF
port 1194
proto udp
dev tun
topology subnet
tun-mtu 1380
mssfix 1340
sndbuf 393216
rcvbuf 393216
ca ca.crt
cert server.crt
key server.key
dh dh.pem
tls-auth ta.key 0
server 10.8.0.0 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS ${OVPN_GW_IP}"
push "block-outside-dns"
keepalive 10 120
data-ciphers AES-256-GCM:AES-128-GCM
persist-key
persist-tun
user nobody
group nogroup
status /var/log/openvpn-status.log
verb 3
EOF

cat > /etc/sysctl.d/99-openvpn.conf <<'EOF'
net.ipv4.ip_forward=1
net.ipv4.ip_nonlocal_bind=1
EOF
sysctl --system >/dev/null

# --- systemd OpenVPN (precisa subir antes para tun0 existir pro unbound) --
if systemctl list-unit-files | grep -q '^openvpn-server@'; then
  systemctl enable --now openvpn-server@server
else
  systemctl enable --now openvpn@server
fi

# Aguarda tun0 subir brevemente
for _ in $(seq 1 15); do
  ip link show tun0 >/dev/null 2>&1 && break
  sleep 1
done

# --- Unbound recursivo local (DNS sai do mesmo IP da VM Azure, zero leak) --
cat > /etc/unbound/unbound.conf.d/ovpn-local.conf <<EOF
server:
    interface: 127.0.0.1
    interface: ${OVPN_GW_IP}
    access-control: 127.0.0.0/8 allow
    access-control: ${OVPN_SUBNET} allow
    access-control: 0.0.0.0/0 refuse
    do-ip4: yes
    do-ip6: no
    do-udp: yes
    do-tcp: yes
    hide-identity: yes
    hide-version: yes
    qname-minimisation: yes
    prefetch: yes
    cache-min-ttl: 60
    so-reuseport: yes
EOF
systemctl enable unbound
systemctl restart unbound

# --- eBPF optional SYN option morph (Linux -> Apple XNU 2-1-3-1-1-8-4-0) ---
mkdir -p /usr/local/src /usr/local/lib /usr/local/sbin
cat > "$EBPF_SRC" <<'BPFEOF'
#include <linux/bpf.h>
#include <linux/pkt_cls.h>
#include <linux/if_ether.h>
#include <linux/ip.h>
#include <linux/tcp.h>
#include <linux/in.h>
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_endian.h>

#define TCP_FLAG_SYN 0x02
#define TCP_FLAG_ACK 0x10

SEC("classifier")
int morph_linux_to_xnu_syn(struct __sk_buff *skb) {
    void *data = (void *)(long)skb->data;
    void *data_end = (void *)(long)skb->data_end;

    struct ethhdr *eth = data;
    if ((void *)(eth + 1) > data_end)
        return TC_ACT_OK;
    if (eth->h_proto != bpf_htons(ETH_P_IP))
        return TC_ACT_OK;

    struct iphdr *iph = (void *)(eth + 1);
    if ((void *)(iph + 1) > data_end)
        return TC_ACT_OK;
    if (iph->protocol != IPPROTO_TCP || iph->ihl != 5)
        return TC_ACT_OK;

    /* Apenas pacotes SYN puros sem payload extra (20B IP + 20B TCP + 20B opts) */
    if (bpf_ntohs(iph->tot_len) != (sizeof(struct iphdr) + sizeof(struct tcphdr) + 20))
        return TC_ACT_OK;

    struct tcphdr *tcph = (void *)(iph + 1);
    if ((void *)(tcph + 1) > data_end)
        return TC_ACT_OK;

    __u8 flags = ((__u8 *)tcph)[13];
    if ((flags & (TCP_FLAG_SYN | TCP_FLAG_ACK)) != TCP_FLAG_SYN)
        return TC_ACT_OK;
    if (tcph->doff != 10)
        return TC_ACT_OK;

    __u8 orig_opts[20];
    __u32 opt_off = sizeof(struct ethhdr) + sizeof(struct iphdr) + sizeof(struct tcphdr);
    if (bpf_skb_load_bytes(skb, opt_off, orig_opts, sizeof(orig_opts)) < 0)
        return TC_ACT_OK;

    /* Assinatura Linux padrão: MSS(2), SACK(4), TS(8), NOP(1), WS(3) */
    if (orig_opts[0] != 2 || orig_opts[4] != 4 || orig_opts[6] != 8 || orig_opts[16] != 1 || orig_opts[17] != 3)
        return TC_ACT_OK;

    if (bpf_skb_change_tail(skb, skb->len + 4, 0) < 0)
        return TC_ACT_OK;

    /* Apple XNU (24B): MSS(2) + NOP(1) + WS(3) + NOP(1)+NOP(1) + TS(8) + SACK(4) + EOL/Pad(0,0) */
    __u8 xnu_opts[24];
    xnu_opts[0]  = 0x02; xnu_opts[1] = 0x04;
    xnu_opts[2]  = orig_opts[2]; xnu_opts[3] = orig_opts[3];
    xnu_opts[4]  = 0x01;
    xnu_opts[5]  = 0x03; xnu_opts[6] = 0x03;
    xnu_opts[7]  = orig_opts[19];
    xnu_opts[8]  = 0x01; xnu_opts[9] = 0x01;
    xnu_opts[10] = 0x08; xnu_opts[11] = 0x0a;
    #pragma unroll
    for (int i = 0; i < 8; i++) {
        xnu_opts[12 + i] = orig_opts[8 + i];
    }
    xnu_opts[20] = 0x04; xnu_opts[21] = 0x02;
    xnu_opts[22] = 0x00; xnu_opts[23] = 0x00;

    if (bpf_skb_store_bytes(skb, opt_off, xnu_opts, sizeof(xnu_opts), 0) < 0)
        return TC_ACT_OK;

    data = (void *)(long)skb->data;
    data_end = (void *)(long)skb->data_end;
    eth = data;
    if ((void *)(eth + 1) > data_end) return TC_ACT_OK;
    iph = (void *)(eth + 1);
    if ((void *)(iph + 1) > data_end) return TC_ACT_OK;
    tcph = (void *)(iph + 1);
    if ((void *)(tcph + 1) > data_end) return TC_ACT_OK;
    if ((void *)((__u8 *)tcph + sizeof(struct tcphdr) + 24) > data_end) return TC_ACT_OK;

    __u16 old_tot_len_be = iph->tot_len;
    __u16 new_tot_len = bpf_ntohs(old_tot_len_be) + 4;
    __u16 new_tot_len_be = bpf_htons(new_tot_len);
    iph->tot_len = new_tot_len_be;
    tcph->doff = 11;

    /* Recalcula checksum IPv4 com fold duplo contra carry */
    iph->check = 0;
    __u64 csum = bpf_csum_diff(0, 0, (__be32 *)iph, sizeof(struct iphdr), 0);
    csum = (csum & 0xffff) + (csum >> 16);
    csum = (csum & 0xffff) + (csum >> 16);
    iph->check = ~csum;

    tcph->check = 0;
    __u32 tcp_len = new_tot_len - sizeof(struct iphdr);
    __be32 pseudo[3];
    pseudo[0] = iph->saddr;
    pseudo[1] = iph->daddr;
    pseudo[2] = bpf_htonl((IPPROTO_TCP << 16) | tcp_len);
    __u64 tcp_csum = bpf_csum_diff(0, 0, pseudo, sizeof(pseudo), 0);
    tcp_csum = bpf_csum_diff(0, 0, (void *)tcph, sizeof(struct tcphdr) + 24, tcp_csum);
    while (tcp_csum >> 16)
        tcp_csum = (tcp_csum & 0xffff) + (tcp_csum >> 16);
    tcph->check = ~tcp_csum;

    return TC_ACT_OK;
}

char _license[] SEC("license") = "GPL";
BPFEOF

if [ "$ENABLE_XNU_EBPF" = "true" ]; then
  if apt-get install -y clang llvm libbpf-dev iproute2 ethtool && \
     { clang -O2 -g -target bpf -I"/usr/include/$(uname -m)-linux-gnu" -c "$EBPF_SRC" -o "$EBPF_OBJ" 2>/dev/null || \
       clang -O2 -g -target bpf -c "$EBPF_SRC" -o "$EBPF_OBJ" 2>/dev/null; }; then
    echo "eBPF XNU SYN morph compilado em $EBPF_OBJ"
  else
    echo "WARN: falha ao compilar eBPF neste kernel; seguindo apenas com TTL/NAT." >&2
  fi
fi

# --- Rede/NAT + TTL=64 + attach TC persistidos via systemd ----------------
cat > "$NET_HELPER" <<EOF
#!/bin/bash
set -euo pipefail
EXT_IF="${EXT_IF}"
OVPN_SUBNET="${OVPN_SUBNET}"
EBPF_OBJ="${EBPF_OBJ}"

iptables -t nat -C POSTROUTING -s "\$OVPN_SUBNET" -o "\$EXT_IF" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -s "\$OVPN_SUBNET" -o "\$EXT_IF" -j MASQUERADE

iptables -C FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
  iptables -I FORWARD 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -C FORWARD -i tun0 -o "\$EXT_IF" -s "\$OVPN_SUBNET" -j ACCEPT 2>/dev/null || \
  iptables -I FORWARD 2 -i tun0 -o "\$EXT_IF" -s "\$OVPN_SUBNET" -j ACCEPT

# Normaliza TTL para 64 na saída da interface pública (iptables xt_TTL com fallback para nftables)
if modprobe xt_TTL >/dev/null 2>&1 && iptables -t mangle -C POSTROUTING -s "\$OVPN_SUBNET" -o "\$EXT_IF" -j TTL --ttl-set 64 2>/dev/null; then
  :
elif modprobe xt_TTL >/dev/null 2>&1 && iptables -t mangle -A POSTROUTING -s "\$OVPN_SUBNET" -o "\$EXT_IF" -j TTL --ttl-set 64 2>/dev/null; then
  :
elif command -v nft >/dev/null 2>&1; then
  nft flush table ip ovpn_ttl 2>/dev/null || true
  nft add table ip ovpn_ttl
  nft add chain ip ovpn_ttl postrouting '{ type filter hook postrouting priority mangle; policy accept; }'
  nft add rule ip ovpn_ttl postrouting oifname "\$EXT_IF" ip saddr "\$OVPN_SUBNET" ip ttl set 64 || \
    echo "WARN: normalização de TTL indisponível neste kernel." >&2
else
  echo "WARN: xt_TTL e nft indisponíveis; TTL permanecerá no decremento padrão." >&2
fi

if [ "${ENABLE_XNU_EBPF}" = "true" ] && [ -f "\$EBPF_OBJ" ]; then
  if command -v ethtool >/dev/null 2>&1; then
    ethtool -K "\$EXT_IF" tx off sg off tso off gso off >/dev/null 2>&1 || true
  fi
  tc qdisc add dev "\$EXT_IF" clsact 2>/dev/null || true
  tc filter replace dev "\$EXT_IF" egress bpf da obj "\$EBPF_OBJ" sec classifier
fi
EOF
chmod 0755 "$NET_HELPER"
"$NET_HELPER"

cat > /etc/systemd/system/azure-ovpn-net.service <<EOF
[Unit]
Description=Azure OpenVPN NAT, TTL=64 normalization, and optional XNU eBPF
After=network-online.target openvpn-server@server.service openvpn@server.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${NET_HELPER}

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable azure-ovpn-net.service >/dev/null 2>&1 || true

# --- client profile (conecta no RELAY, não na Azure) ----------------------
# Se você for importar dentro do OpenWrt/namespace mantendo rotas do host,
# adicione `route-nopull` manualmente ou use policy routing na tabela do OpenWrt.
pem() { sed -n '/-----BEGIN/,/-----END/p' "$1"; }
OUT="/root/${CLIENT_NAME}.ovpn"
cat > "$OUT" <<EOF
client
dev tun
proto udp
remote ${RELAY_IP} 1194
tun-mtu 1380
mssfix 1340
sndbuf 393216
rcvbuf 393216
resolv-retry infinite
nobind
persist-key
persist-tun
remote-cert-tls server
data-ciphers AES-256-GCM:AES-128-GCM
verb 3
<ca>
$(pem pki/ca.crt)
</ca>
<cert>
$(pem "pki/issued/${CLIENT_NAME}.crt")
</cert>
<key>
$(pem "pki/private/${CLIENT_NAME}.key")
</key>
<tls-auth>
$(pem pki/ta.key)
</tls-auth>
key-direction 1
EOF
chmod 600 "$OUT"

echo "OpenVPN server no ar (udp/1194) com Unbound local (${OVPN_GW_IP}:53) + NAT/TTL=64 em ${EXT_IF}."
echo "Profile gerado: $OUT (remote ${RELAY_IP} 1194 -> relay GCP -> aqui)"
