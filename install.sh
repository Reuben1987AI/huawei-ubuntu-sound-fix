#!/bin/bash
# Install the Huawei MateBook soundcard monitor.
# Run as root: sudo bash install.sh
set -e

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run as root: sudo bash install.sh" >&2
    exit 1
fi

cd "$(dirname "$0")"

install_deps() {
    if command -v pacman >/dev/null 2>&1; then
        echo "Installing dependencies with pacman..."
        # Never use -Sy on Arch/Omarchy: a partial upgrade is unsafe.
        pacman -S --needed --noconfirm alsa-tools alsa-utils jq
    elif command -v apt >/dev/null 2>&1; then
        echo "Installing dependencies with apt..."
        apt update
        apt install -y alsa-tools alsa-utils jq
    elif command -v dnf >/dev/null 2>&1; then
        echo "Installing dependencies with dnf..."
        dnf install -y alsa-tools alsa-utils jq
    elif command -v zypper >/dev/null 2>&1; then
        echo "Installing dependencies with zypper..."
        zypper install -y alsa-tools alsa-utils jq
    else
        echo "No supported package manager found. Install alsa-tools, alsa-utils and jq manually." >&2
        exit 1
    fi
}

missing=""
for bin in hda-verb amixer pactl pw-link jq setpriv; do
    command -v "$bin" >/dev/null 2>&1 || missing="$missing $bin"
done
if [ -n "$missing" ]; then
    echo "Missing:$missing"
    install_deps
fi

for bin in hda-verb amixer pactl pw-link jq setpriv; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        echo "$bin is still missing." >&2
        exit 1
    fi
done

echo "Copying files..."
install -m 755 huawei-soundcard-headphones-monitor.sh \
    /usr/local/bin/huawei-soundcard-headphones-monitor.sh
install -m 644 huawei-soundcard-headphones-monitor.service \
    /etc/systemd/system/huawei-soundcard-headphones-monitor.service

if [ ! -e /etc/default/huawei-soundcard-monitor ]; then
    cat > /etc/default/huawei-soundcard-monitor <<'EOF'
# auto | speaker | headphones
#
# "auto" follows the headphone jack. Use "speaker" or "headphones" to force a
# mode, e.g. if the jack detection on this machine is stuck.
MODE=auto
EOF
fi

echo "Starting daemon..."
systemctl daemon-reload
systemctl enable huawei-soundcard-headphones-monitor.service >/dev/null 2>&1 || true
systemctl restart huawei-soundcard-headphones-monitor.service

sleep 2
if systemctl is-active --quiet huawei-soundcard-headphones-monitor.service; then
    echo "Ready. Current mode:"
    journalctl -u huawei-soundcard-headphones-monitor -n 5 --no-pager \
        | sed -n 's/.*\(mode -> .*\)/  \1/p'
    echo "Audio uses the persistent 'Huawei Media' output."
    echo "If playback was already running, restart it once."
else
    echo "Service failed to start. Check:" >&2
    echo "  journalctl -u huawei-soundcard-headphones-monitor -n 50" >&2
    exit 1
fi
