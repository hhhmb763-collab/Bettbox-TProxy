#!/system/bin/sh
# Bettbox-TProxy boot autostart (installed to /data/adb/service.d/bettbox.sh).
# KernelSU/Magisk late_start service: runs after /data is mounted, as root,
# independent of the app and of credential-encrypted storage.
# The enable flag is checked inside bettbox-proxy.sh (boot subcommand).
# The APK does not bundle a mihomo core; if it was never downloaded/imported
# (or was deleted), log the reason to startup.log and write no rules.
BASE=/data/adb/bettbox
mkdir -p "$BASE/logs" "$BASE/run" 2>/dev/null
if [ ! -x "$BASE/bettbox-proxy.sh" ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null) FAILED: boot autostart: $BASE/bettbox-proxy.sh missing; no iptables rules written" >> "$BASE/logs/startup.log" 2>/dev/null
    exit 1
fi
if [ ! -x "$BASE/mihomo" ]; then
    echo "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null) FAILED: boot autostart: core $BASE/mihomo missing or not executable; open the app to download/import it. No iptables rules written." >> "$BASE/logs/startup.log" 2>/dev/null
    exit 1
fi
exec "$BASE/bettbox-proxy.sh" boot >> "$BASE/run/boot.log" 2>&1
