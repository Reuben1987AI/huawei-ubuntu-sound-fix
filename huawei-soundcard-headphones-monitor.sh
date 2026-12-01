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
# Override the jack in /etc/default/huawei-soundcard-monitor:
#   MODE=auto        follow the headphone jack (default)
#   MODE=speaker     force speakers
#   MODE=headphones  force headphones

set -u

MODE_FILE=/etc/default/huawei-soundcard-monitor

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

# Only the pin select needs enforcing. The codec restores EAPD by itself and
# it does not affect the headphone path (the Speaker switch stays off).
route_ok() {
    local want_sel=0 sel
    if [ "$1" = speaker ]; then want_sel=1; fi
    sel=$(pin_sel)
    if [ -n "$sel" ] && [ "$sel" != "$want_sel" ]; then return 1; fi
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
pactl_pw() {
    local uid=$PW_UID gid home
    [ -n "$uid" ] || return 1
    gid=$(id -g "$uid" 2>/dev/null) || gid=$uid
    home=$(getent passwd "$uid" 2>/dev/null | cut -d: -f6)
    setpriv --reuid="$uid" --regid="$gid" --init-groups \
        env HOME="${home:-/}" XDG_RUNTIME_DIR="/run/user/$uid" \
        pactl "$@"
}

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
    local cur new i vol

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
                    # Follow the analog output, but never steal an
                    # HDMI/Bluetooth default.
                    case "$cur" in
                        *HiFi__*|"")
                            if [ "$new" != "$cur" ]; then
                                pactl_pw set-default-sink "$new" >/dev/null 2>&1 \
                                    && log "default sink -> $new"
                            fi
                            ;;
                    esac
                    if [ "$(pactl_pw get-sink-mute "$new" 2>/dev/null | awk '{print $2}')" = yes ]; then
                        pactl_pw set-sink-mute "$new" 0 >/dev/null 2>&1 && log "unmuted $new"
                    fi
                    vol=$(pactl_pw get-sink-volume "$new" 2>/dev/null \
                        | grep -o '[0-9]\+%' | head -n1)
                    if [ "$vol" = 0% ]; then
                        pactl_pw set-sink-volume "$new" 60% >/dev/null 2>&1 \
                            && log "volume -> 60%"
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
            if discover_card \
                && [ "$(active_profile)" != "$(profile_for "$applied")" ]; then
                log "profile drifted, restoring $applied"
                set_profile "$applied"
                apply_mode "$applied"
            fi
        fi

        sleep 1
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
