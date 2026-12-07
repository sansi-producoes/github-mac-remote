#!/bin/bash
# keep-alive.sh - Keep session alive and show countdown

set -e

# Duration in hours (default 2)
DURATION_HOURS="${DURATION_HOURS:-2}"
KEEPALIVE_INTERVAL="${KEEPALIVE_INTERVAL:-300}" # Log heartbeat every 5 minutes
WATCHDOG_INTERVAL="${WATCHDOG_INTERVAL:-15}"   # Check RustDesk health every 15 seconds
WARNING_15MIN="${WARNING_15MIN:-true}"
WARNING_5MIN="${WARNING_5MIN:-true}"

# Prevent macOS display/system sleep from freezing RustDesk + QEMU/OpenWrt mid-session
sudo pmset -a sleep 0 displaysleep 0 disksleep 0 standby 0 autopoweroff 0 powernap 0 >/dev/null 2>&1 || true
caffeinate -dimsu -w $$ >/dev/null 2>&1 &

# Calculate end time
DURATION_SECONDS=$((DURATION_HOURS * 3600))
START_TIME=$(date +%s)
END_TIME=$((START_TIME + DURATION_SECONDS))

# RustDesk watchdog: the remote user gets frozen out when the host app dies.
# Each keep-alive cycle checks the process and respawns it if it crashed.
ensure_rustdesk() {
    if ! pgrep -if "RustDesk.app/Contents/MacOS/rustdesk" >/dev/null 2>&1; then
        echo ""
        echo "🔄 RustDesk died — respawning at $(date '+%H:%M:%S')"
        nohup /Applications/RustDesk.app/Contents/MacOS/rustdesk >/tmp/rustdesk.log 2>&1 &
        sleep 5
        if pgrep -if "RustDesk.app/Contents/MacOS/rustdesk" >/dev/null 2>&1; then
            echo "🔄 RustDesk respawned OK"
        else
            echo "⚠️ RustDesk respawn attempt failed"
        fi
    fi
}

echo ""
echo "⏱️  Session keep-alive started"
echo "   Duration: ${DURATION_HOURS} hour(s)"
echo "   End time: $(date -r ${END_TIME} '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -d @${END_TIME} '+%Y-%m-%d %H:%M:%S')"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

warned_15min=false
warned_5min=false

while true; do
    CURRENT_TIME=$(date +%s)
    REMAINING=$((END_TIME - CURRENT_TIME))
    
    if [ $REMAINING -le 0 ]; then
        echo ""
        echo "⏰ Session time expired. Shutting down..."
        break
    fi
    
    # RustDesk watchdog: respawn the remote-access app if it crashed
    ensure_rustdesk

    # Calculate human-readable time
    HOURS=$((REMAINING / 3600))
    MINUTES=$(((REMAINING % 3600) / 60))
    SECONDS=$((REMAINING % 60))
    
    # 15 minute warning
    if [ $REMAINING -le 900 ] && [ "$warned_15min" = false ] && [ "$WARNING_15MIN" = "true" ]; then
        echo ""
        echo "⚠️  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "⚠️  WARNING: Session ends in 15 minutes!"
        echo "⚠️  Save your work and prepare to reconnect if needed."
        echo "⚠️  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        warned_15min=true
    fi
    
    # 5 minute warning
    if [ $REMAINING -le 300 ] && [ "$warned_5min" = false ] && [ "$WARNING_5MIN" = "true" ]; then
        echo ""
        echo "🚨 ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "🚨 URGENT: Session ends in 5 minutes!"
        echo "🚨 ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        warned_5min=true
    fi
    
    # Heartbeat every KEEPALIVE_INTERVAL seconds (while checking RustDesk every WATCHDOG_INTERVAL seconds)
    NOW_ELAPSED=$((CURRENT_TIME - START_TIME))
    if [ $((NOW_ELAPSED % KEEPALIVE_INTERVAL)) -lt "$WATCHDOG_INTERVAL" ]; then
        printf "\r💓 [%02d:%02d:%02d remaining] Session active - $(date '+%H:%M:%S')     \n" $HOURS $MINUTES $SECONDS
    fi
    
    SLEEP_TIME=$((REMAINING < WATCHDOG_INTERVAL ? REMAINING : WATCHDOG_INTERVAL))
    sleep $SLEEP_TIME
done

echo ""
echo "👋 Session ended. Thank you for using GitHub Mac Remote!"
