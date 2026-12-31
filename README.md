<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/pictures/hero-dark.png">
    <img src="docs/pictures/hero-light.png" width="860" alt="Bubble: a Linux desktop on an unfolded iPhone, and the list of computers on a folded one">
  </picture>
</p>

<p align="center">
  Screen, sound, keyboard, pointer, clipboard and files, encrypted end to end,<br>
  over your own network or Tailscale. <b>No accounts. No servers.</b>
</p>

<p align="center">
  <a href="https://github.com/ChainedTears/bubble/releases/latest/download/Bubble.dmg"><b>Mac</b></a>
  &nbsp;&nbsp;·&nbsp;&nbsp;
  <a href="https://github.com/ChainedTears/bubble/releases/download/v0.2.0/Bubble.ipa"><b>iPhone</b></a>
  &nbsp;&nbsp;·&nbsp;&nbsp;
  <a href="https://github.com/ChainedTears/bubble/releases/download/v0.3.0/bubble_0.3.0_amd64.deb"><b>Linux</b></a>
</p>

<br>

<table>
<tr>
<td width="330"><img src="docs/pictures/open.gif" width="300" alt="Tapping a computer: the line under it lifts off, scribbles while it waits, and draws the edge of the screen"></td>
<td>

### One line, all the way in

Tap a computer and the line it sits on comes loose, scribbles while it waits,
and draws the edge of your screen. Close it, and the screen folds back into
the line.

### Made to fit

The computer's desktop takes the exact size of your screen, and changes with it
when you unfold the phone, turn it, or resize the window.

### A trackpad, not a touchscreen

The pointer is drawn on the phone, so it moves without waiting for the network.
Tap, drag, scroll with two fingers, and hold <kbd>⌘</kbd> or <kbd>Super</kbd>
with one finger while another moves a window.

### Desktop or game

On a Mac, <kbd>⌃⌘G</kbd> switches between the two. **Remote desktop** draws the
pointer on your Mac, so it never waits. **Game** leaves it to the other computer
and passes on your mouse's exact movement, so aiming works.

</td>
</tr>
</table>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/pictures/phones-dark.png">
    <img src="docs/pictures/phones-light.png" width="860" alt="Picking a computer, the menu with every tool, and the keyboard with extra keys">
  </picture>
</p>

## Pair once

1. On the computer you want to reach, open Bubble, choose **Share**, then **Show the code**.
2. On an iPhone, **scan it**. On another computer, choose **Connect** and **type the letters** under it.

That's all, for good. The code carries the computer's local and Tailscale
addresses, works once, and expires after five minutes. Press and hold a computer
to rename it or change its settings; **Forget** on the computer locks a device out.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/pictures/desktops-dark.png">
    <img src="docs/pictures/desktops-light.png" width="860" alt="The code on a Mac, and a Linux desktop in a window on another computer">
  </picture>
</p>

## Install

<details open>
<summary><b>Mac</b> &nbsp;macOS 26</summary>
<br>

Open [`Bubble.dmg`](https://github.com/ChainedTears/bubble/releases/latest/download/Bubble.dmg) and drag Bubble to Applications.

Bubble isn't registered with Apple, so macOS refuses it the first time: open
System Settings, Privacy & Security, and choose **Open Anyway**. Then allow Screen
Recording and Accessibility.
</details>

<details>
<summary><b>iPhone</b> &nbsp;iOS 26</summary>
<br>

Open [`Bubble.ipa`](https://github.com/ChainedTears/bubble/releases/download/v0.2.0/Bubble.ipa) with AltStore or
another way to sideload. With a free Apple ID it has to be refreshed every seven
days, which AltStore can do in the background.
</details>

<details>
<summary><b>Linux</b> &nbsp;Debian 13 or similar</summary>
<br>

Download the package from [Releases](https://github.com/ChainedTears/bubble/releases/latest), then:

```sh
sudo apt install ./bubble_*_amd64.deb
```

Open Bubble, choose **Turn on sharing**, and log out and in once. Sharing needs
GNOME 48 on Wayland and a graphics card with VA-API. Connecting to other
computers doesn't.

Bubble works on the lock screen. To reach the login screen too, before anybody
has logged in, run `sudo bubble-login-screen` once; `sudo bubble-login-screen remove`
undoes it.
</details>

## What works where

| Sharing from | Mac | Linux |
|:--|:-:|:-:|
| Screen, sound, keys, pointer | ✓ | ✓ |
| Clipboard and files | ✓ | ✓ |
| iPhone as microphone | with [BlackHole](https://existential.audio/blackhole/) | ✓ |
| iPhone as camera | with [OBS](https://obsproject.com)'s virtual camera | in apps that use PipeWire |
| Gamepad | – | ✓ |
| Lock screen | not tested yet | ✓ |
| Login screen | – | with `bubble-login-screen` |

macOS lets apps create a gamepad only with a permission that Apple grants. The
iPhone as microphone or camera on a Mac hasn't been tested much yet.

## Build it yourself

| | Command | Needs |
|:--|:--|:--|
| Mac | `apps/macos/make-dmg.sh` | Xcode |
| iPhone | `apps/ios/make-ipa.sh` | Xcode |
| Linux | `BUBBLE_LINUX=<ssh name> hosts/linux/package.sh` | a Linux computer with podman, reached over ssh |

```
BubbleKit      protocol, encryption and video, shared by the Apple apps
apps/ios       the iPhone app
apps/macos     the Mac app, both ends
hosts/linux    the Linux service and app, in Rust and GTK 4
docs           how it works, and test vectors both languages must match
```

[How it works](docs/DESIGN.md) covers the transport, pairing and encryption.

## License

[MIT](LICENSE). The fonts, Source Serif 4 and Instrument Sans, are under the
[SIL Open Font License](hosts/linux/fonts).
