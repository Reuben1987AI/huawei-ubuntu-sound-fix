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
        echo "Using pacman to install dependencies..."
        # Do not use -Sy here: on Arch/Omarchy a partial upgrade is unsafe.
        pacman -S --needed --noconfirm alsa-tools alsa-utils
    elif command -v apt >/dev/null 2>&1; then
        echo "Using apt to install dependencies..."
        apt update
        apt install -y alsa-tools alsa-utils
    elif command -v dnf >/dev/null 2>&1; then
        echo "Using dnf to install dependencies..."
        dnf install -y alsa-tools alsa-utils
    elif command -v zypper >/dev/null 2>&1; then
        echo "Using zypper to install dependencies..."
        zypper install -y alsa-tools alsa-utils hda-verb
    elif command -v eopkg >/dev/null 2>&1; then
        echo "Using eopkg to install dependencies..."
        eopkg up
        eopkg it alsa-tools alsa-utils -y
    else
        echo "No supported package manager found. Install alsa-tools and alsa-utils manually." >&2
        exit 1
    fi
}

if ! command -v hda-verb >/dev/null 2>&1 || ! command -v amixer >/dev/null 2>&1; then
    install_deps
fi

if ! command -v hda-verb >/dev/null 2>&1; then
    echo "hda-verb is still missing (it comes from the alsa-tools package)." >&2
    exit 1
fi

echo "Copying files..."
install -m 755 huawei-soundcard-headphones-monitor.sh /usr/local/bin/huawei-soundcard-headphones-monitor.sh
install -m 644 huawei-soundcard-headphones-monitor.service /etc/systemd/system/huawei-soundcard-headphones-monitor.service

if [ ! -e /etc/default/huawei-soundcard-monitor ]; then
    echo "Installing default mode (auto)..."
    cat > /etc/default/huawei-soundcard-monitor <<'EOF'
# auto | speaker | headphones
#
# "auto" follows the headphone jack. Use "speaker" or "headphones" to force
# a mode, e.g. if the jack detection on this machine is stuck.
MODE=auto
EOF
fi

echo "Setting up daemon..."
systemctl daemon-reload
systemctl enable --now huawei-soundcard-headphones-monitor.service
systemctl restart huawei-soundcard-headphones-monitor.service

card=$(awk '/sof-hda-dsp|SN6140|Conexant/ {print $1; exit}' /proc/asound/cards 2>/dev/null)
if [ -n "$card" ]; then
    jack=$(amixer -c"$card" cget iface=CARD,name='Headphone Jack' 2>/dev/null \
        | sed -n 's/^[[:space:]]*: values=//p' | head -n1)
    if [ "$jack" = "on" ]; then
        echo
        echo "Note: 'Headphone Jack' currently reports 'on'."
        echo "If nothing is plugged into the jack, detection is stuck; force the speakers with:"
        echo "  sudo sed -i 's/^MODE=.*/MODE=speaker/' /etc/default/huawei-soundcard-monitor"
        echo "  sudo systemctl restart huawei-soundcard-headphones-monitor"
    fi
fi

echo "Complete! Check with: systemctl status huawei-soundcard-headphones-monitor"
