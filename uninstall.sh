#!/bin/bash
# Uninstall the Huawei MateBook soundcard monitor.
# Run as root: sudo bash uninstall.sh
set -e

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run as root: sudo bash uninstall.sh" >&2
    exit 1
fi

echo "Stopping daemon..."
systemctl disable --now huawei-soundcard-headphones-monitor.service 2>/dev/null || true

echo "Removing program..."
rm -f /usr/local/bin/huawei-soundcard-headphones-monitor.sh
rm -f /etc/systemd/system/huawei-soundcard-headphones-monitor.service

systemctl daemon-reload
echo "Uninstalled. Goodbye 😿"
