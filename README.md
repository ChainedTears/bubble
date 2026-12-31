# Bubble

Use your computers from your iPhone, or one computer from another. Screen,
sound, keyboard, pointer, clipboard and files, encrypted end to end, over your
own network or Tailscale. No accounts and no servers.

## Install

Download the files from this page's Releases.

| | File | Needs |
|---|---|---|
| Mac | `Bubble.dmg` | macOS 26 |
| iPhone | `Bubble.ipa` | iOS 26 and a way to sideload, such as AltStore |
| Linux | `bubble_*_amd64.deb` | Debian 13 or similar. Sharing needs GNOME 48 on Wayland and a graphics card with VA-API; connecting to others doesn't |

**Mac:** drag Bubble to Applications and open it. Bubble isn't registered with
Apple, so macOS refuses the first time: open System Settings, Privacy &
Security, and choose Open Anyway. Then allow Screen Recording and Accessibility.

**Linux:** `sudo apt install ./bubble_*_amd64.deb`, open Bubble, choose Turn on
sharing, then log out and in once.

**iPhone:** open the IPA with AltStore. With a free Apple ID it has to be
refreshed every seven days, which AltStore does by itself.

## Pair, once

On the computer you want to reach, open Bubble, choose Share, then Show the code.

- From an iPhone: Add a computer, and scan it.
- From another computer: Connect, and type the letters under it.

The code holds the computer's local and Tailscale addresses. It works once and
for five minutes; after that the device can always connect. Forget removes it.
On the phone, press and hold a computer to rename it or change its settings.

## What works where

| | Mac | Linux |
|---|---|---|
| Screen, sound, keys, pointer, clipboard, files | yes | yes |
| iPhone as microphone | with [BlackHole](https://existential.audio/blackhole/) | yes |
| iPhone as camera | with [OBS](https://obsproject.com)'s virtual camera | apps that use PipeWire cameras |
| Gamepad | no: macOS needs a permission only Apple grants | yes |
