#!/bin/bash
# setup-udp-relay.sh — nó "Spectrum" do diagrama: relay UDP/1194 -> Azure OpenVPN.
# Caminho: BlackBird -> 35.215.247.149:1194/udp -> [DNAT+MASQUERADE aqui]
#          -> 40.119.97.75:1194/udp (OpenVPN server).
# Roda NA VM GCP (proxy-pool-01) como root. Idempotente; persistido via
# systemd (udp-relay.service). Sem daemon em userspace: o conntrack do kernel
# mantém a sessão OpenVPN bidirecional.
set -euo pipefail

ORIGIN="${AZURE_ORIGIN:-40.119.97.75}"
LPORT="${LPORT:-1194}"
OPORT="${OPORT:-1194}"
INSTALL_PATH="/usr/local/sbin/setup-udp-relay.sh"

# Copia o script para um caminho fixo para o systemd executar no boot
if [ "${BASH_SOURCE[0]:-$0}" != "$INSTALL_PATH" ] && [ -f "${BASH_SOURCE[0]:-$0}" ]; then
  install -m 0755 "${BASH_SOURCE[0]:-$0}" "$INSTALL_PATH"
fi

sysctl -w net.ipv4.ip_forward=1 >/dev/null

# --- PREROUTING DNAT (remove cópias velhas antes de re-add) --------------
while iptables -t nat -C PREROUTING -p udp --dport "$LPORT" \
      -j DNAT --to-destination "$ORIGIN:$OPORT" 2>/dev/null; do
  iptables -t nat -D PREROUTING -p udp --dport "$LPORT" \
      -j DNAT --to-destination "$ORIGIN:$OPORT"
done
iptables -t nat -A PREROUTING -p udp --dport "$LPORT" \
    -j DNAT --to-destination "$ORIGIN:$OPORT"

# --- POSTROUTING MASQUERADE (caminho de resposta via conntrack) ----------
while iptables -t nat -C POSTROUTING -d "$ORIGIN" -p udp --dport "$OPORT" \
      -j MASQUERADE 2>/dev/null; do
  iptables -t nat -D POSTROUTING -d "$ORIGIN" -p udp --dport "$OPORT" \
      -j MASQUERADE
done
iptables -t nat -A POSTROUTING -d "$ORIGIN" -p udp --dport "$OPORT" \
    -j MASQUERADE

# --- FORWARD bidirecional (ida + retorno ESTABLISHED,RELATED / sport) ----
iptables -C FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
  iptables -I FORWARD 1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

while iptables -C FORWARD -p udp -d "$ORIGIN" --dport "$OPORT" -j ACCEPT 2>/dev/null; do
  iptables -D FORWARD -p udp -d "$ORIGIN" --dport "$OPORT" -j ACCEPT
done
iptables -I FORWARD 2 -p udp -d "$ORIGIN" --dport "$OPORT" -j ACCEPT

while iptables -C FORWARD -p udp -s "$ORIGIN" --sport "$OPORT" -j ACCEPT 2>/dev/null; do
  iptables -D FORWARD -p udp -s "$ORIGIN" --sport "$OPORT" -j ACCEPT
done
iptables -I FORWARD 3 -p udp -s "$ORIGIN" --sport "$OPORT" -j ACCEPT

# --- Persistência via systemd (sempre atualizado com ORIGIN/portas atuais) -
cat > /etc/systemd/system/udp-relay.service <<EOF
[Unit]
Description=UDP ${LPORT} DNAT Relay to Azure OpenVPN (${ORIGIN}:${OPORT})
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=AZURE_ORIGIN=${ORIGIN}
Environment=LPORT=${LPORT}
Environment=OPORT=${OPORT}
ExecStart=${INSTALL_PATH}

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable udp-relay.service >/dev/null 2>&1 || true

echo "udp-relay OK: 0.0.0.0:$LPORT/udp -> $ORIGIN:$OPORT/udp (bidirecional + systemd)"
