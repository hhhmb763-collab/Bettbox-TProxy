#!/system/bin/sh
# Bettbox-TProxy boot autostart (installed to /data/adb/service.d/bettbox.sh).
# KernelSU/Magisk late_start service: runs after /data is mounted, as root,
# independent of the app and of credential-encrypted storage.
# The enable flag is checked inside bettbox-proxy.sh (boot subcommand).
exec /data/adb/bettbox/bettbox-proxy.sh boot >> /data/adb/bettbox/run/boot.log 2>&1
