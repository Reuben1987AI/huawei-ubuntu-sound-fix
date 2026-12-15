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

A daemon monitors the headphone jack and sets the codec route. On the Omarchy
branch it also keeps a persistent PipeWire output so playback does not lose its
device when the ALSA card profile changes.

## Omarchy branch

This branch adapts the daemon to Arch + PipeWire/WirePlumber, as shipped by
Omarchy.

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

### How the hardware works

The headphone jack and the internal speaker amplifier share the analog output
line of pin `0x16`.

* `0x16` selects DAC `0x10` (headphones) or `0x11` (speaker).
* The speaker amplifier is switched by EAPD on pin `0x17`.
* The headphone jack tap is opened by GPIO1 driven low.
* The generic HDA driver does not know this wiring, so it can enable both
  outputs or leave both silent.

### What the daemon does

On every jack change (or forced mode), the daemon:

* switches the ALSA card between the `Headphones` and `Speaker` UCM profiles;
* sets pin `0x16` to the matching DAC, EAPD on `0x17`, GPIO1, and the
  Speaker/Headphone mixer switches;
* re-checks pin `0x16`, EAPD, and GPIO1 every second and re-applies the full
  route when the codec driver restores its own defaults.

The re-check matters because the speaker amplifier shares the pin `0x16` line.
If the driver turns EAPD back on while headphones are selected, the speakers
start playing the headphone signal, so both outputs are audible.

### Why the persistent output

The two UCM profiles expose two different analog sinks. Switching profiles
destroys one sink and creates the other. A browser attached to the old sink
sees its output device disappear and may pause a video.

The daemon creates a null sink named `Huawei Media` (`huawei_media`) and links
its monitor to the current hardware sink:

```text
application -> Huawei Media (persistent) -> Speaker or Headphones sink
```

`Huawei Media` never disappears during a jack change. Only the second link is
recreated, so playback keeps its PipeWire device and continues.

The daemon makes `Huawei Media` the default output when the previous default
was analog, `Huawei Media`, or empty. An HDMI or Bluetooth default is left
alone.

`Huawei Media` carries the user-facing volume. The hardware sink is kept at
100% and unmuted. The daemon uses `pactl` and `pw-link` as the desktop user
through `setpriv`; `hda-verb` still needs root.

The bridge is created and maintained by the daemon, not by a separate config
file. If PipeWire restarts, the next maintenance pass recreates it.

### Install

```bash
git checkout omarchy
sudo bash install.sh
```

The installer:

* checks/installs `alsa-tools`, `alsa-utils`, and `jq`;
* copies the daemon to `/usr/local/bin/huawei-soundcard-headphones-monitor.sh`;
* installs the unit at
  `/etc/systemd/system/huawei-soundcard-headphones-monitor.service`;
* creates `/etc/default/huawei-soundcard-monitor` with `MODE=auto` if it does
  not exist;
* enables and starts the service.

If audio was already playing during installation, restart it once so it picks
the new `Huawei Media` output.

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

### Verify

```bash
systemctl status huawei-soundcard-headphones-monitor
journalctl -u huawei-soundcard-headphones-monitor -f
```

Expected journal lines on a plug/unplug:

```text
mode -> speaker
profile -> HiFi (HDMI1, HDMI2, HDMI3, Mic1, Mic2, Speaker)
bridge -> huawei_media
default sink -> huawei_media
hardware sink -> ...HiFi__Speaker__sink
mode -> headphones
profile -> HiFi (HDMI1, HDMI2, HDMI3, Headphones, Mic1, Mic2)
hardware sink -> ...HiFi__Headphones__sink
```

`bridge ->` and `default sink ->` appear only when the daemon creates the
bridge or changes the default.

Check the bridge, default, and links:

```bash
pactl list short sinks | grep huawei_media
pactl get-default-sink
pw-link -l | grep huawei_media
```

Check the codec gates:

```bash
grep -A6 '^Node 0x16 ' /proc/asound/card0/codec#0
grep -A6 '^Node 0x17 ' /proc/asound/card0/codec#0
grep 'IO\[1\]:' /proc/asound/card0/codec#0
```

Headphones: `0x16` connection `0x10*`, EAPD `0x17` value `0x0`, GPIO1 `data=0`.
Speakers: `0x16` connection `0x11*`, EAPD `0x17` value `0x2`, GPIO1 `data=2`.

Start audio, plug or unplug the headphones, and confirm the same application
stream keeps playing while `Huawei Media` stays the default output.

On this machine, a running stream stayed on `huawei_media` across a forced
speaker-to-headphones switch. The default stayed `huawei_media`; only the link
to the hardware sink changed.

### Uninstall

```bash
sudo bash uninstall.sh
```

The uninstaller stops the service, moves the default output back to a physical
sink if needed, unloads the `Huawei Media` module, and removes the daemon, unit,
and `/etc/default/huawei-soundcard-monitor`.

### Known limitations

* The physical `Speaker` and `Headphones` sinks remain in the output switcher.
  Choosing them directly bypasses the bridge and can make media pause again.
  Use `Huawei Media` for the protected analog path.
* HDMI, Bluetooth, and other non-analog defaults are left alone, so they do not
  pass through the bridge.
* While `Huawei Media` is the default, the daemon links it directly to the
  hardware sink. An intermediate DSP/tuning sink is not used on that path.
* The daemon checks the bridge and profile every 30 seconds. A manual change to
  the physical analog sink can therefore last until the next check.

### Kernel fix

There is an upstream ALSA patch for related Huawei MateBook 16s units
(`0x19e5:0x3291` through `0x19e5:0x3294`) that implements the shared-line
routing and EAPD/GPIO gating in the Conexant driver:

<https://lkml.iu.edu/hypermail/linux/kernel/2610.3/01058.html>

This machine reports subsystem `0x19e5:0x3281`, and kernel
`7.2.15-4-omarchy` has no quirk for it. The daemon's EAPD/GPIO re-check is the
userspace compensation.

The kernel quirk only fixes which transducer plays. It does not change how
PipeWire exposes the two UCM profiles, so the `Huawei Media` bridge remains
useful for uninterrupted browser playback.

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
* [Genetic Search TS](https://github.com/Smoren/genetic-search-ts) — Multiprocessing Genetic Algorithm Implementation in TypeScript.
* [AbstractRepo](https://github.com/Smoren/abstractrepo-pypi) - Python Abstract Repository Pattern Components (with SQLAlchemy support).
* [Schemator PHP](https://github.com/Smoren/schemator-php) — Schematic data mapper for converting nested data structures (any composition of associative arrays, non-associative arrays and objects) according to the given conversion schema.
* [ArrayView PHP](https://github.com/Smoren/arrayview-php) — tools for creating array views for easy data manipulation, access elements using Python-like slice notation, enable efficient selection using index lists or boolean masks.
