#!/bin/bash
#
# huawei-soundcard-headphones-monitor.sh
# Omarchy / PipeWire edition.
#
# Hardware quirk (Huawei MateBook 14s/16s, Conexant SN6140 / Realtek):
#   0x01 - Audio Function Group
#   0x10 - Headphones DAC
#   0x11 - Speaker DAC
#   0x16 - Headphones Jack
#   0x17 - Internal Speaker
#
# The Internal Speaker pin (0x17) ignores its own connection select and follows
# the Headphones Jack pin (0x16). The headphone path also needs GPIO1 low, the
# speaker path GPIO1 high + EAPD on 0x17.
#
# Differences from the Ubuntu/Fedora version:
#   - PipeWire on this machine exposes the analog output as two mutually
#     exclusive card profiles ("...Headphones..."/"...Speaker..."), not as
#     ports of a single sink, so the daemon switches the card profile.
#   - The card/profile/sink names are discovered at runtime instead of being
#     hard-coded.
#   - Jack state is read from the "Headphone Jack" card control (or HDA pin
#     sense as a fallback), not from the "Headphone" mixer switch.
#   - The codec state is re-applied after suspend/power management resets it.
#
# Manual override: put MODE=speaker or MODE=headphones in
# /etc/default/huawei-soundcard-monitor (MODE=auto is the default).

set -u

MODE_FILE=/etc/default/huawei-soundcard-monitor
HDA_DEV=""
CARD_INDEX=""
AUDIO_USER=""
CARD_NAME=""
SPK_PROFILE=""
HP_PROFILE=""

log() {
    printf '%s %s\n' "$(date '+%F %T')" "$*"
}

# --- hardware -------------------------------------------------------------

find_card_index() {
    CARD_INDEX=$(awk '/sof-hda-dsp|SN6140|CX11970|Conexant/ {print $1; exit}' \
        /proc/asound/cards 2>/dev/null)
    if [ -n "$CARD_INDEX" ]; then
        HDA_DEV="/dev/snd/hwC${CARD_INDEX}D0"
        return 0
    fi
    HDA_DEV=""
    return 1
}

hda() {
    [ -n "$HDA_DEV" ] || return 1
    hda-verb "$HDA_DEV" "$@" >/dev/null 2>&1
}

speaker_mode() {
    hda 0x16 0x701 0x0001   # pin 0x16 -> speaker DAC 0x11
    hda 0x17 0x70C 0x0002   # enable speaker EAPD
    hda 0x1  0x717 0x0002   # GPIO1 direction = output
    hda 0x1  0x716 0x0002   # GPIO1 unmask
    hda 0x1  0x715 0x0002   # GPIO1 high
}

headphone_mode() {
    hda 0x16 0x701 0x0000   # pin 0x16 -> headphone DAC 0x10
    hda 0x17 0x70C 0x0000   # disable speaker EAPD
    hda 0x1  0x717 0x0002   # GPIO1 direction = output
    hda 0x1  0x716 0x0002   # GPIO1 unmask
    hda 0x1  0x715 0x0000   # GPIO1 low
}

apply_mode() {
    if [ "$1" = "speaker" ]; then
        speaker_mode
    else
        headphone_mode
    fi
}

jack_plugged() {
    local v

    if [ -n "$CARD_INDEX" ]; then
        v=$(amixer -c"$CARD_INDEX" cget iface=CARD,name='Headphone Jack' 2>/dev/null \
            | sed -n 's/^[[:space:]]*: values=//p' | head -n1)
        case "$v" in
            on)  return 0 ;;
            off) return 1 ;;
        esac
    fi

    # Fallback: HDA GET_PIN_SENSE on the headphone pin (bit 31 = present).
    v=$(hda-verb "$HDA_DEV" 0x16 0xF09 0 2>/dev/null | awk '/^value/{print $3; exit}')
    [ -n "$v" ] && (( (v & 0x80000000) != 0 ))
}

eapd_value() {
    [ -n "$HDA_DEV" ] || return 1
    hda-verb "$HDA_DEV" 0x17 0xF0C 0 2>/dev/null | awk '/^value/{print $3; exit}'
}

pin_sel() {
    [ -n "$HDA_DEV" ] || return 1
    hda-verb "$HDA_DEV" 0x16 0xF01 0 2>/dev/null | awk '/^value/{print $3; exit}'
}

# --- PipeWire -------------------------------------------------------------

find_audio_user() {
    AUDIO_USER=$(ps -C pipewire -o user= 2>/dev/null | head -n1 | tr -d ' ')
    if [ -z "$AUDIO_USER" ]; then
        AUDIO_USER=$(ps -C pulseaudio -o user= 2>/dev/null | head -n1 | tr -d ' ')
    fi
    [ -n "$AUDIO_USER" ]
}

as_audio_user() {
    local uid
    [ -n "$AUDIO_USER" ] || return 1
    uid=$(id -u "$AUDIO_USER" 2>/dev/null) || return 1
    runuser -u "$AUDIO_USER" -- env XDG_RUNTIME_DIR="/run/user/${uid}" "$@"
}

pactl_audio() {
    as_audio_user pactl "$@"
}

# Discover the ALSA card and its analog profiles from "pactl list cards".
find_profiles() {
    local out line name card=""

    find_audio_user || return 1
    command -v pactl >/dev/null 2>&1 || return 1

    out=$(pactl_audio list cards 2>/dev/null) || return 1
    [ -n "$out" ] || return 1

    CARD_NAME=""
    SPK_PROFILE=""
    HP_PROFILE=""

    while IFS= read -r line; do
        case "$line" in
            $'\tName: '*)
                card=${line#*$'\tName: '}
                card=${card%%$'\t'*}
                ;;
            $'\t\t'*)
                name=${line#$'\t\t'}
                name=${name%%:*}
                case "$name" in
                    HiFi*Speaker*)    CARD_NAME="$card"; SPK_PROFILE="$name" ;;
                    HiFi*Headphones*) CARD_NAME="$card"; HP_PROFILE="$name" ;;
                esac
                ;;
        esac
    done <<< "$out"

    [ -n "$CARD_NAME" ] && [ -n "$SPK_PROFILE" ] && [ -n "$HP_PROFILE" ]
}

active_profile() {
    pactl_audio list cards 2>/dev/null \
        | sed -n 's/^[[:space:]]*Active Profile: //p' \
        | head -n1
}

profile_for_mode() {
    case "$1" in
        speaker)    printf '%s' "$SPK_PROFILE" ;;
        headphones) printf '%s' "$HP_PROFILE" ;;
    esac
}

# --- main -----------------------------------------------------------------

main() {
    log "starting"

    while ! find_card_index || [ ! -e "$HDA_DEV" ]; do
        log "waiting for the HDA codec..."
        sleep 2
    done
    log "using $HDA_DEV (card index $CARD_INDEX)"

    find_audio_user || true

    local last_mode=""
    local ticks=0
    local want want_profile active cur_eapd want_eapd cur_sel want_sel warned=0

    while :; do
        MODE=auto
        if [ -r "$MODE_FILE" ]; then
            # shellcheck disable=SC1090
            . "$MODE_FILE"
        fi

        if [ "$MODE" = "speaker" ] || [ "$MODE" = "headphones" ]; then
            want=$MODE
        elif jack_plugged; then
            want=headphones
        else
            want=speaker
        fi

        if [ "$want" != "$last_mode" ]; then
            log "mode -> $want"
            apply_mode "$want"
            last_mode=$want
            ticks=0
        fi

        # Keep the PipeWire card profile in sync (every 2 seconds).
        if [ $((ticks % 4)) -eq 0 ]; then
            if find_profiles; then
                want_profile=$(profile_for_mode "$want")
                active=$(active_profile)
                if [ -n "$want_profile" ] && [ "$active" != "$want_profile" ]; then
                    if pactl_audio set-card-profile "$CARD_NAME" "$want_profile" >/dev/null 2>&1; then
                        log "profile -> $want_profile"
                        sleep 0.3
                        apply_mode "$want"
                        warned=0
                    elif [ "$warned" -eq 0 ]; then
                        log "warning: cannot switch the PipeWire profile yet"
                        warned=1
                    fi
                fi
            fi
        fi

        # Re-apply if suspend, power management or the jack handler reset the
        # codec routing (the jack handler often puts pin 0x16 back on DAC 0x10).
        want_eapd=0x0
        want_sel=0x0
        if [ "$want" = "speaker" ]; then
            want_eapd=0x2
            want_sel=0x1
        fi
        reset=0
        cur_eapd=$(eapd_value)
        [ -n "$cur_eapd" ] && [ "$cur_eapd" != "$want_eapd" ] && reset=1
        cur_sel=$(pin_sel)
        [ -n "$cur_sel" ] && [ "$cur_sel" != "$want_sel" ] && reset=1
        if [ "$reset" -eq 1 ]; then
            log "codec routing reset, re-applying $want mode"
            apply_mode "$want"
        fi

        sleep 0.5
        ticks=$((ticks + 1))
    done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
