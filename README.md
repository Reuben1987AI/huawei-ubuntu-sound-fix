# Huawei Matebook 14s / 16s soundcard fix for Ubuntu / Fedora / Arch / Omarchy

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

## Install

```bash
sudo bash install.sh
```

## Omarchy / PipeWire notes

On Omarchy (Arch + PipeWire + WirePlumber) the analog output is exposed as two
mutually exclusive ALSA card profiles instead of two ports on one sink:

```text
HiFi (HDMI1, HDMI2, HDMI3, Headphones, Mic1, Mic2)   # headphone path
HiFi (HDMI1, HDMI2, HDMI3, Mic1, Mic2, Speaker)      # speaker path
```

The daemon:

* reads the jack from the `Headphone Jack` ALSA card control;
* switches the card to the matching profile and keeps the analog sink as the
  default (it never steals an HDMI/Bluetooth default);
* unmutes the sink if PipeWire had it muted;
* applies the HDA route: `0x16 0x701 0x1` + GPIO1 high + EAPD for speakers,
  `0x16 0x701 0x0` + GPIO1 low for headphones;
* re-asserts the pin select if the codec resets it (for example after an
  audio stream is created or the codec powers back up).

The service runs as root because `hda-verb` needs `/dev/snd/hwC0D0`. PipeWire
commands are executed as the desktop user with `setpriv`, so no PAM session is
created and `runuser` noise is avoided.

To force an output instead of following the jack, edit
`/etc/default/huawei-soundcard-monitor`:

```bash
sudo sed -i 's/^MODE=.*/MODE=speaker/' /etc/default/huawei-soundcard-monitor
```

Valid values are `auto` (default), `speaker`, and `headphones`. The daemon
re-reads the file within a second; no restart needed.

## Daemon control commands
```bash
systemctl status huawei-soundcard-headphones-monitor
systemctl restart huawei-soundcard-headphones-monitor
systemctl start huawei-soundcard-headphones-monitor
systemctl stop huawei-soundcard-headphones-monitor
```

## Environment

This fix definitely works under Ubuntu 22.04 and Fedora 39 for laptop model Huawei MateBook 14s.

The `omarchy` branch was adapted for:

```text
HUAWEI CREF-XX (MateBook), Conexant SN6140, codec subsystem 0x19e53281
Omarchy 4.5, kernel 7.2.x, PipeWire 1.6.x + WirePlumber 0.5.x
```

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

## Say thanks

If you want to thank me for this solution, you can subscribe to my [Github profile](https://github.com/Smoren) and also give stars to [my open source projects](https://github.com/Smoren?tab=repositories&q=&type=public&language=&sort=stargazers), e.g.:
* [MolecuLarva](https://github.com/Smoren/molecular-ts) — Virtual chemistry simultaion. Visualization of the behavior of particles in 2-dimensional and 3-dimensional space for artifical life research.
* [IterTools TS](https://github.com/Smoren/itertools-ts) — Extended itertools port for TypeScript and JavaScript. Provides a huge set of functions for working with iterable collections (including async ones).
* [Genetic Search TS](https://github.com/Smoren/genetic-search-ts) — Multiprocessing Genetic Algorithm Implementation for TypeScript.
* [AbstractRepo](https://github.com/Smoren/abstractrepo-pypi) - Python Abstract Repository Pattern Components (with SQLAlchemy support).
* [Schemator PHP](https://github.com/Smoren/schemator-php) — Schematic data mapper for converting nested data structures (any composition of associative arrays, non-associative arrays and objects) according to the given conversion schema.
* [ArrayView PHP](https://github.com/Smoren/array-view-php) — tools to create array views for easy data manipulation, select elements using Python-like slice notation, enable efficient selection of elements using index lists and boolean masks.
