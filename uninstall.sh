#!/bin/bash
# Uninstall the Huawei MateBook soundcard monitor.
# Run as root: sudo bash uninstall.sh
set -e

if [ "$(id -u)" -ne 0 ]; then
    echo "Please run as root: sudo bash uninstall.sh" >&2
    exit 1
fi

# Find the desktop user whose PipeWire instance holds the bridge sink.
AUDIO_USER="${SUDO_USER:-}"
if [ -z "$AUDIO_USER" ] || [ "$AUDIO_USER" = root ]; then
    AUDIO_USER=$(ps -C pipewire -o user= 2>/dev/null | head -n1 | tr -d ' ')
fi

as_audio() {
    local uid gid home
    [ -n "${AUDIO_USER:-}" ] || return 1
    uid=$(id -u "$AUDIO_USER" 2>/dev/null) || return 1
    gid=$(id -g "$AUDIO_USER" 2>/dev/null) || gid=$uid
    home=$(getent passwd "$AUDIO_USER" 2>/dev/null | cut -d: -f6)
    setpriv --reuid="$uid" --regid="$gid" --init-groups \
        env HOME="${home:-/}" XDG_RUNTIME_DIR="/run/user/$uid" "$@"
}

echo "Stopping daemon..."
systemctl disable --now huawei-soundcard-headphones-monitor.service 2>/dev/null || true

if [ -n "${AUDIO_USER:-}" ]; then
    current_sink=$(as_audio pactl get-default-sink 2>/dev/null || true)
    if [ "$current_sink" = "huawei_media" ]; then
        replacement=$(as_audio pactl list short sinks 2>/dev/null \
            | awk '$2 != "huawei_media" && $2 ~ /HiFi__/ {print $2; exit}')
        if [ -z "$replacement" ]; then
            replacement=$(as_audio pactl list short sinks 2>/dev/null \
                | awk '$2 != "huawei_media" {print $2; exit}')
        fi
        if [ -n "$replacement" ]; then
            as_audio pactl set-default-sink "$replacement" >/dev/null 2>&1 || true
            echo "Default output restored to $replacement."
        fi
    fi

    echo "Removing the Huawei Media bridge..."
    for mod in $(as_audio pactl list short modules 2>/dev/null \
        | awk -F'\t' '$2 == "module-null-sink" && $3 ~ /(^|[[:space:]])sink_name=huawei_media([[:space:]]|$)/ {print $1}'); do
        as_audio pactl unload-module "$mod" >/dev/null 2>&1 || true
    done
fi

echo "Removing program..."
rm -f /usr/local/bin/huawei-soundcard-headphones-monitor.sh
rm -f /etc/systemd/system/huawei-soundcard-headphones-monitor.service
rm -f /etc/default/huawei-soundcard-monitor

systemctl daemon-reload
echo "Uninstalled. Goodbye 😿"
