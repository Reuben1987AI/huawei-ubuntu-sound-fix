#!/bin/bash
#
# Huawei MateBook 14s/16s (CREF-XX, Conexant SN6140) sound fix.
# Omarchy edition: Arch + PipeWire/WirePlumber. The service runs as root.
#
# Codec quirk:
#   Node 0x16 (headphone jack) selects DAC 0x10 (headphones) or 0x11 (speaker).
#   The internal speaker pin 0x17 follows that selection. The speaker path also
#   needs GPIO1 high and EAPD enabled; the headphone path needs GPIO1 low and
#   EAPD disabled.
#
# PipeWire exposes the analog output as two UCM profiles, "...Speaker" and
# "...Headphones". This daemon follows the headphone jack (or a forced MODE),
# switches the card profile, then applies the codec route.
#
# A persistent "Huawei Media" null sink is the default output for the analog
# path. Playback keeps its device while the daemon swaps the card profile and
# reconnects the null sink to the new hardware sink.
#
# Override the jack in /etc/default/huawei-soundcard-monitor:
#   MODE=auto        follow the headphone jack (default)
#   MODE=speaker     force speakers
#   MODE=headphones  force headphones

set -u

MODE_FILE=/etc/default/huawei-soundcard-monitor

BRIDGE_SINK=huawei_media
BRIDGE_DESC="Huawei Media"

CARD_INDEX=0
CODEC=/proc/asound/card0/codec#0
HDA_DEV=/dev/snd/hwC0D0
CARD_NAME=""
SPK_PROFILE=""
HP_PROFILE=""
PW_UID=""

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }

# --- codec ----------------------------------------------------------------

find_codec() {
    local i
    i=$(awk '/sof-hda-dsp|SN6140|CX11970|Conexant/ {print $1; exit}' \
        /proc/asound/cards 2>/dev/null)
    [ -n "$i" ] || i=0
    CARD_INDEX=$i
    CODEC="/proc/asound/card${CARD_INDEX}/codec#0"
    HDA_DEV="/dev/snd/hwC${CARD_INDEX}D0"
    [ -r "$CODEC" ] && [ -e "$HDA_DEV" ]
}

hda() { hda-verb "$HDA_DEV" "$@" >/dev/null 2>&1; }

apply_speaker() {
    hda 0x16 0x701 0x1      # pin 0x16 -> speaker DAC 0x11
    hda 0x17 0x70C 0x2      # speaker EAPD on
    hda 0x1  0x717 0x2      # GPIO1 = output
    hda 0x1  0x716 0x2      # GPIO1 unmask
    hda 0x1  0x715 0x2      # GPIO1 high
    amixer -q -c"$CARD_INDEX" sset Speaker on   >/dev/null 2>&1 || true
    amixer -q -c"$CARD_INDEX" sset Headphone off >/dev/null 2>&1 || true
}

apply_headphones() {
    hda 0x16 0x701 0x0      # pin 0x16 -> headphone DAC 0x10
    hda 0x17 0x70C 0x0      # speaker EAPD off
    hda 0x1  0x717 0x2      # GPIO1 = output
    hda 0x1  0x716 0x2      # GPIO1 unmask
    hda 0x1  0x715 0x0      # GPIO1 low
    amixer -q -c"$CARD_INDEX" sset Speaker off  >/dev/null 2>&1 || true
    amixer -q -c"$CARD_INDEX" sset Headphone on >/dev/null 2>&1 || true
}

apply_mode() {
    if [ "$1" = speaker ]; then apply_speaker; else apply_headphones; fi
}

# Current pin 0x16 select: 1 = DAC 0x11 (speaker), 0 = DAC 0x10 (headphones).
pin_sel() {
    awk '
        $0 ~ "^Node 0x16 " { n = 1; next }
        n && /^Node /      { n = 0 }
        n && /0x10.*0x11/  { print ($0 ~ /0x11\*/ ? 1 : 0); exit }
    ' "$CODEC" 2>/dev/null
}

# EAPD value on node 0x17: 2 = speaker amp on, 0 = off.
eapd_17() {
    awk '
        $0 ~ "^Node 0x17 " { n = 1; next }
        n && /^Node /      { n = 0 }
        n && /EAPD 0x/     {
            line = $0
            sub(/^.*EAPD 0x/, "", line)
            sub(/:.*/, "", line)
            print line
            exit
        }
    ' "$CODEC" 2>/dev/null
}

# GPIO1 state as three fields: enable dir data.
gpio1_state() {
    awk '
        /^  IO\[1\]:/ {
            en = dir = dat = ""
            if (match($0, /enable=[0-9]+/)) en = substr($0, RSTART + 7, RLENGTH - 7)
            if (match($0, /dir=[0-9]+/))    dir = substr($0, RSTART + 4, RLENGTH - 4)
            if (match($0, /data=[0-9]+/))   dat = substr($0, RSTART + 5, RLENGTH - 5)
            print en, dir, dat
            exit
        }
    ' "$CODEC" 2>/dev/null
}

# Enforce every codec gate, not just the pin select. The driver restores
# EAPD and GPIO1 after runtime power transitions; with headphones the
# speaker amp shares the pin 0x16 line, so a restored EAPD makes the
# speakers play the headphone signal too.
route_ok() {
    local want_sel=0 want_eapd=0 want_gpio=0
    local sel eapd gpio en dir dat
    if [ "$1" = speaker ]; then
        want_sel=1
        want_eapd=2
        want_gpio=2
    fi

    sel=$(pin_sel)
    if [ -n "$sel" ] && [ "$sel" != "$want_sel" ]; then return 1; fi

    eapd=$(eapd_17)
    if [ -n "$eapd" ] && [ "$eapd" != "$want_eapd" ]; then return 1; fi

    gpio=$(gpio1_state)
    if [ -n "$gpio" ]; then
        read -r en dir dat <<< "$gpio"
        if [ "$en" != 1 ] || [ "$dir" != 1 ] || [ "$dat" != "$want_gpio" ]; then
            return 1
        fi
    fi

    return 0
}

jack_state() {
    amixer -c"$CARD_INDEX" cget iface=CARD,name='Headphone Jack' 2>/dev/null \
        | sed -n 's/^[[:space:]]*: values=//p' | head -n1
}

# --- PipeWire -------------------------------------------------------------

# The PipeWire socket is world-writable, so the root service can talk to it
# directly; no runuser/PAM session needed.
find_pipewire() {
    if [ -n "$PW_UID" ] && [ -S "/run/user/$PW_UID/pipewire-0" ]; then
        export XDG_RUNTIME_DIR="/run/user/$PW_UID"
        return 0
    fi
    local u
    u=$(ps -C pipewire -o user= 2>/dev/null | head -n1 | tr -d ' ')
    [ -n "$u" ] || u=$(ps -C pulseaudio -o user= 2>/dev/null | head -n1 | tr -d ' ')
    [ -n "$u" ] || return 1
    PW_UID=$(id -u "$u" 2>/dev/null) || return 1
    export XDG_RUNTIME_DIR="/run/user/$PW_UID"
    [ -S "$XDG_RUNTIME_DIR/pipewire-0" ]
}

# pactl refuses to connect to another user's server as root, so drop to the
# audio user with setpriv (no PAM session, unlike runuser/su).
run_as_audio() {
    local uid=$PW_UID gid home
    [ -n "$uid" ] || return 1
    gid=$(id -g "$uid" 2>/dev/null) || gid=$uid
    home=$(getent passwd "$uid" 2>/dev/null | cut -d: -f6)
    setpriv --reuid="$uid" --regid="$gid" --init-groups \
        env HOME="${home:-/}" XDG_RUNTIME_DIR="/run/user/$uid" \
        "$@"
}

pactl_pw() { run_as_audio pactl "$@"; }
pwlink_pw() { run_as_audio pw-link "$@"; }

discover_card() {
    local json
    find_pipewire || return 1
    json=$(pactl_pw -f json list cards 2>/dev/null) || return 1
    [ -n "$json" ] || return 1

    CARD_NAME=$(printf '%s' "$json" | jq -r '
        .[]
        | select((.profiles | keys | any(test("Speaker")))
             and (.profiles | keys | any(test("Headphones"))))
        | .name' | head -n1)
    [ -n "$CARD_NAME" ] || return 1

    SPK_PROFILE=$(printf '%s' "$json" | jq -r --arg c "$CARD_NAME" '
        .[] | select(.name == $c) | .profiles | keys[]
        | select(test("Speaker"))' | head -n1)
    HP_PROFILE=$(printf '%s' "$json" | jq -r --arg c "$CARD_NAME" '
        .[] | select(.name == $c) | .profiles | keys[]
        | select(test("Headphones"))' | head -n1)

    [ -n "$SPK_PROFILE" ] && [ -n "$HP_PROFILE" ]
}

active_profile() {
    pactl_pw -f json list cards 2>/dev/null \
        | jq -r --arg c "$CARD_NAME" \
            '.[] | select(.name == $c) | .active_profile' | head -n1
}

profile_for() {
    if [ "$1" = speaker ]; then printf '%s' "$SPK_PROFILE"; else printf '%s' "$HP_PROFILE"; fi
}

sink_for() {
    local re
    if [ "$1" = speaker ]; then re='Speaker__sink'; else re='Headphones__sink'; fi
    pactl_pw -f json list sinks 2>/dev/null \
        | jq -r --arg re "$re" '.[] | select(.name | contains($re)) | .name' | head -n1
}

bridge_exists() {
    pactl_pw -f json list sinks 2>/dev/null \
        | jq -e --arg n "$BRIDGE_SINK" 'any(.[]; .name == $n)' >/dev/null 2>&1
}

# Create the persistent output the browser plays to. Copy the current analog
# sink's volume and mute once, so installing does not jump the volume.
ensure_bridge() {
    local ref=${1:-} vol muted i
    find_pipewire || return 1
    bridge_exists && return 0

    if [ -n "$ref" ] && [ "$ref" != "$BRIDGE_SINK" ]; then
        vol=$(pactl_pw get-sink-volume "$ref" 2>/dev/null \
            | grep -o '[0-9]\+%' | head -n1)
        muted=$(pactl_pw get-sink-mute "$ref" 2>/dev/null | awk '{print $2}')
    fi

    pactl_pw load-module module-null-sink \
        "sink_name=$BRIDGE_SINK" \
        "sink_properties=device.description=$BRIDGE_DESC" >/dev/null 2>&1 || return 1

    for i in 1 2 3 4 5; do
        bridge_exists && break
        sleep 0.2
    done
    bridge_exists || return 1

    if [ -n "${vol:-}" ]; then
        pactl_pw set-sink-volume "$BRIDGE_SINK" "$vol" >/dev/null 2>&1 || true
    fi
    if [ "${muted:-}" = yes ]; then
        pactl_pw set-sink-mute "$BRIDGE_SINK" 1 >/dev/null 2>&1 || true
    fi
    log "bridge -> $BRIDGE_SINK"
    return 0
}

# Keep the bridge linked to the current hardware sink. The bridge takes over
# the user-facing volume, so the hardware sink stays at unity and unmuted.
maintain_bridge() {
    local mode=$1 cur=$2 hw
    find_pipewire || return 1
    hw=$(sink_for "$mode")
    [ -n "$hw" ] || return 1
    ensure_bridge "$hw" || return 1

    case "$cur" in
        *HiFi__*|"$BRIDGE_SINK"|"")
            if [ "$(pactl_pw get-default-sink 2>/dev/null)" != "$BRIDGE_SINK" ]; then
                pactl_pw set-default-sink "$BRIDGE_SINK" >/dev/null 2>&1 \
                    && log "default sink -> $BRIDGE_SINK"
            fi
            ;;
    esac

    pactl_pw set-sink-mute "$hw" 0 >/dev/null 2>&1 || true
    pactl_pw set-sink-volume "$hw" 100% >/dev/null 2>&1 || true

    pwlink_pw "$BRIDGE_SINK:monitor_FL" "$hw:playback_FL" >/dev/null 2>&1 || true
    pwlink_pw "$BRIDGE_SINK:monitor_FR" "$hw:playback_FR" >/dev/null 2>&1 || true
    return 0
}

set_profile() {
    local mode=$1 prof
    prof=$(profile_for "$mode")
    [ -n "$prof" ] || return 1
    [ "$(active_profile)" = "$prof" ] && return 0
    pactl_pw set-card-profile "$CARD_NAME" "$prof" >/dev/null 2>&1 || return 1
    log "profile -> $prof"
    sleep 0.3
    return 0
}

# --- main -----------------------------------------------------------------

main() {
    log "starting"

    while ! find_codec; do
        log "waiting for the codec"
        sleep 2
    done
    log "using $HDA_DEV (card $CARD_INDEX)"

    local MODE want applied="" jack last_jack="" stable=0 ticks=0
    local cur new i

    while :; do
        MODE=auto
        if [ -r "$MODE_FILE" ]; then
            # shellcheck disable=SC1090
            . "$MODE_FILE"
        fi

        jack=$(jack_state)
        if [ -n "$jack" ]; then
            if [ -z "$last_jack" ]; then
                # Trust the first reading, so boot does not briefly pick the
                # wrong output before the debounce counter fills up.
                last_jack=$jack
                stable=2
            elif [ "$jack" = "$last_jack" ]; then
                stable=$((stable + 1))
            else
                last_jack=$jack
                stable=1
            fi
        fi

        if [ "$MODE" = speaker ] || [ "$MODE" = headphones ]; then
            want=$MODE
        elif [ -n "$jack" ] && [ "$stable" -ge 2 ]; then
            if [ "$jack" = on ]; then want=headphones; else want=speaker; fi
        else
            want=${applied:-speaker}
        fi

        if [ "$want" != "$applied" ]; then
            log "mode -> $want"

            if discover_card; then
                cur=$(pactl_pw get-default-sink 2>/dev/null)
                set_profile "$want" || log "warning: could not switch the PipeWire profile"

                new=""
                for i in 1 2 3 4 5; do
                    new=$(sink_for "$want")
                    [ -n "$new" ] && break
                    sleep 0.2
                done

                if [ -n "$new" ]; then
                    if maintain_bridge "$want" "$cur"; then
                        log "hardware sink -> $new"
                    else
                        log "warning: could not route $BRIDGE_DESC to $new"
                    fi
                fi
            fi

            apply_mode "$want"
            applied=$want
            ticks=0
        fi

        if ! route_ok "$applied"; then
            log "codec route drifted, re-applying $applied"
            apply_mode "$applied"
        fi

        ticks=$((ticks + 1))
        if [ -z "$CARD_NAME" ]; then
            # PipeWire may not be up yet (boot/login); retry cheaply.
            if [ $((ticks % 10)) -eq 0 ]; then
                discover_card
            fi
        elif [ $((ticks % 30)) -eq 0 ]; then
            if discover_card; then
                cur=$(pactl_pw get-default-sink 2>/dev/null)
                if [ "$(active_profile)" != "$(profile_for "$applied")" ]; then
                    log "profile drifted, restoring $applied"
                    set_profile "$applied"
                    apply_mode "$applied"
                fi
                if ! maintain_bridge "$applied" "$cur"; then
                    log "warning: could not maintain the $BRIDGE_DESC route"
                fi
            fi
        fi

        sleep 1
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
