# Huawei Matebook 14s / 16s soundcard fix for Ubuntu / Fedora / Arch / Omarchy

> **Branch:** `omarchy` — Arch + PipeWire/WirePlumber port. The `master` branch
> is the original Ubuntu/Fedora version.

## Problem

The headphone and speaker channels are mixed up in the sound card driver for Linux distributions.

When headphones are connected, the system considers that sound should be output from the speakers. When the headphones are off, the system tries to output sound through them.

### Problem details (found [here](https://github.com/thesofproject/linux/issues/3350#issuecomment-1301070327))

Looks like there is some weird hardware design, because from my prospective, the interesting widgets are:
* 0x01 - Audio Function Group
* 0x10 - Headphones DAC (really both devices connected here)
* 0x11 - Speaker DAC
* 0x16 - Headphones Jack
* 0x17 - Internal Speaker

And:

* widgets 0x16 and 0x17 simply should be connected to different DACs 0x10 and 0x11, but Internal Speaker 0x17 ignores the connection select command and use the value from Headphones Jack 0x16.
* Headphone Jack 0x16 is controlled with some weird stuff so it should be enabled with GPIO commands for Audio Group 0x01.
* Internal Speaker 0x17 is coupled with Headphone Jack 0x16 so it should be explicitly disabled with EAPD/BTL Enable command.

## Solution

A daemon has been implemented that monitors the connection/disconnection of headphones and accesses the sound card device in order to switch playback to the right place.

## Omarchy branch

This branch adapts the daemon to Arch + PipeWire/WirePlumber, as shipped by
Omarchy. It is based on `master`, but the PipeWire plumbing is different.

### Tested environment

```text
Laptop:      HUAWEI CREF-XX (MateBook)
Codec:       Conexant SN6140
Subsystem:   0x19e53281
OS:          Omarchy 4.5.0-3 (Arch)
Kernel:      7.2.15-4-omarchy
PipeWire:    1.6.9
WirePlumber: 0.5.18
pactl:       17.0
```

### What is different from `master`

On Omarchy the analog output is exposed as two **mutually exclusive UCM
profiles**, not as two ports of one sink:

```text
HiFi (HDMI1, HDMI2, HDMI3, Headphones, Mic1, Mic2)   # headphone path
HiFi (HDMI1, HDMI2, HDMI3, Mic1, Mic2, Speaker)      # speaker path
```

`pactl set-sink-port` cannot switch between them, because the `Speaker` port
does not exist in the Headphones profile (and vice versa). This branch
therefore:

* switches the ALSA card profile instead of a sink port;
* discovers the card and both profile names at runtime with
  `pactl -f json list cards` + `jq` (no hard-coded names);
* reads the jack from the `Headphone Jack` ALSA card control, not from the
  `Headphone` mixer switch;
* applies the proven HDA route after every profile switch:
  * speakers: `0x16 0x701 0x1`, EAPD on `0x17`, GPIO1 high;
  * headphones: `0x16 0x701 0x0`, EAPD off, GPIO1 low;
* re-asserts the pin select if the codec resets it (for example after an audio
  stream is created or the codec powers back up);
* unmutes the PipeWire sink if it was muted (a muted sink caused silent
  speakers even with a correct codec route).

The service runs as root because `hda-verb` needs `/dev/snd/hwC0D0`. PipeWire
commands are executed as the desktop user with `setpriv`, so no PAM session is
created and `runuser` log noise is avoided.

### Install

```bash
git checkout omarchy
sudo bash install.sh
```

The installer:

* installs `alsa-tools`, `alsa-utils` and `jq` with `pacman -S --needed`
  (it never uses `-Sy`);
* copies the daemon to `/usr/local/bin/huawei-soundcard-headphones-monitor.sh`;
* installs the unit at
  `/etc/systemd/system/huawei-soundcard-headphones-monitor.service`;
* creates `/etc/default/huawei-soundcard-monitor` with `MODE=auto` if it does
  not exist;
* enables and starts the service.

Uninstall:

```bash
sudo bash uninstall.sh
```

### Configuration

`/etc/default/huawei-soundcard-monitor`:

```bash
MODE=auto        # follow the headphone jack (default)
MODE=speaker     # force the internal speakers
MODE=headphones  # force the headphone output
```

The daemon re-reads the file about once a second, so no restart is needed.

```bash
sudo sed -i 's/^MODE=.*/MODE=speaker/' /etc/default/huawei-soundcard-monitor
sudo sed -i 's/^MODE=.*/MODE=auto/'    /etc/default/huawei-soundcard-monitor
```

### Verify it is working

```bash
systemctl status huawei-soundcard-headphones-monitor
journalctl -u huawei-soundcard-headphones-monitor -f
```

Expected journal lines on a plug/unplug:

```text
mode -> speaker
profile -> HiFi (HDMI1, HDMI2, HDMI3, Mic1, Mic2, Speaker)
default sink -> ...HiFi__Speaker__sink
mode -> headphones
profile -> HiFi (HDMI1, HDMI2, HDMI3, Headphones, Mic1, Mic2)
default sink -> ...HiFi__Headphones__sink
```

Check the codec route directly:

```bash
# speakers:   0x10 0x11*
# headphones: 0x10* 0x11
awk '/^Node 0x16 /{n=1;next} n&&/^Node /{n=0} n&&/0x10.*0x11/{print; exit}' \
    /proc/asound/card0/codec#0

# jack state (on = plugged)
amixer -c0 cget iface=CARD,name='Headphone Jack'

# active profile
pactl list cards | grep 'Active Profile'
```

### Known limitation

Switching between the two profiles destroys the current PipeWire sink and
creates the other one. A running application can therefore see its output
device disappear for a moment when you plug or unplug the headphones; browsers
such as YouTube/Brave may pause playback and need to be resumed. The audio
route itself is correct and the daemon recovers immediately.

This is a limitation of the two-profile UCM model, not of the jack detection.
A single-profile variant that keeps one sink alive and only changes the codec
route would avoid the pause, but it would no longer show a separate
"Headphones" device in the desktop audio UI. That variant is not implemented
here.

## Daemon control commands
```bash
systemctl status huawei-soundcard-headphones-monitor
systemctl restart huawei-soundcard-headphones-monitor
systemctl start huawei-soundcard-headphones-monitor
systemctl stop huawei-soundcard-headphones-monitor
```

## Environment

`master` definitely works under Ubuntu 22.04 and Fedora 39 for laptop model
Huawei MateBook 14s.

```bash
$ inxi -F
System:
  Host: smorenbook Kernel: 5.15.0-78-generic x86_64 bits: 64
    Desktop: GNOME 42.9 Distro: Ubuntu 22.04.3 LTS (Jammy Jellyfish)
Machine:
  Type: Laptop System: HUAWEI product: HKF-WXX v: M1010
    serial: <superuser required>
  Mobo: HUAWEI model: HKF-WXX-PCB v: M1010 serial: <superuser required>
    UEFI: HUAWEI v: 1.06 date: 07/22/2022
```

The `omarchy` branch was tested on the environment listed under
[Tested environment](#tested-environment).

## Say thanks

If you want to thank me for this solution, you can subscribe to my [Github profile](https://github.com/Smoren) and also give stars to [my open source projects](https://github.com/Smoren?tab=repositories&q=&type=public&language=&sort=stargazers), e.g.:
* [MolecuLarva](https://github.com/Smoren/molecular-ts) — Virtual chemistry simultaion. Visualization of the behavior of particles in 2-dimensional and 3-dimensional space for artifical life research.
* [IterTools TS](https://github.com/Smoren/itertools-ts) — Extended itertools port for TypeScript and JavaScript. Provides a huge set of functions for working with iterable collections (including async ones).
* [Genetic Search TS](https://github.com/Smoren/genetic-search-ts) — Multiprocessing Genetic Algorithm Implementation for TypeScript.
* [AbstractRepo](https://github.com/Smoren/abstractrepo-pypi) - Python Abstract Repository Pattern Components (with SQLAlchemy support).
* [Schemator PHP](https://github.com/Smoren/schemator-php) — Schematic data mapper for converting nested data structures (any composition of associative arrays, non-associative arrays and objects) according to the given conversion schema.
* [ArrayView PHP](https://github.com/Smoren/array-view-php) — tools to create array views for easy data manipulation, select elements using Python-like slice notation, enable efficient selection of elements using index lists and boolean masks.
