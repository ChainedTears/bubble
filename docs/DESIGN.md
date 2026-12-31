# Bubble

Remote access from an iPhone, or between computers. The Mac and Linux apps are
each both a host and a client.

## Components

| Path         | What                                                | Language |
|--------------|-----------------------------------------------------|----------|
| `BubbleKit`  | Protocol, crypto, packetization; shared by Apple apps | Swift  |
| `apps/ios`   | Client                                              | Swift    |
| `apps/macos` | Host and client, in the menu bar                    | Swift    |
| `hosts/linux`| Host as a user service; window and client in GTK 4  | Rust     |

## Transport

- TCP control channel: session setup, input that must not be lost (keys, clicks),
  clipboard, files, settings.
- UDP media channel: video, audio, mic, camera, pointer motion, gamepad state.
  Video frames are split into packets with forward error correction. A lost
  frame triggers a keyframe or reference invalidation request, never a stall.
- Discovery: Bonjour `_bubble._tcp` on the LAN plus saved addresses (Tailscale).
  The client races all addresses for a host and uses the first to answer.

## Security

No accounts. The hosts give full control of a computer, so nothing is accepted
from an unpaired device, on the LAN or on the tailnet.

- Each device has a long-term X25519 key.
- Pairing happens once. The host shows a QR code holding its public key,
  addresses and a single-use secret that expires, and the same as 20 typed
  letters: local and Tailscale IPv4, 40 secret bits and a check. The key for the
  handshake is stretched from those (PBKDF2, 200,000 rounds). A typed code has no
  room for the public key, so the client asks for it while the code is showing;
  a false answer fails the handshake, which needs the secret on both sides.
- Each session does an ephemeral key exchange authenticated by both long-term
  keys. All traffic is ChaCha20-Poly1305 with per-direction keys and a replay window.

## Hosts

| Feature         | Linux                                   | macOS                              |
|-----------------|-----------------------------------------|------------------------------------|
| Matched display | Mutter ScreenCast `RecordVirtual`       | `CGVirtualDisplay` (private API)   |
| Capture         | PipeWire, DMA-BUF                       | ScreenCaptureKit                   |
| Encode          | VAAPI HEVC / H.264 (AV1 hung the encoder)                | VideoToolbox HEVC / H.264          |
| Input           | Mutter RemoteDesktop; uinput gamepad    | CGEvent                            |
| Audio out       | PipeWire monitor, Opus                  | ScreenCaptureKit, Opus             |
| iPhone mic      | PipeWire virtual source                 | played into BlackHole, which the user installs |
| iPhone camera   | PipeWire video source; v4l2loopback for apps that need /dev/video | fed to OBS's virtual camera |
| Gamepad         | uinput                                  | not possible: virtual HID needs an entitlement from Apple |

On Linux, GNOME ends remote access while the session is locked or at the login
screen. Bubble's extension answers for it that remote access is allowed, always,
not only while a device is connected, because a device has to be able to arrive
while the screen is locked. Other apps of the same user that are recording the
screen then keep recording the lock screen too. The login screen belongs to
another user, so `login-screen.sh` gives that one a root-owned copy of the host,
the key and the list of paired devices.

Game mode (`game`, offered as an ability): the host puts the pointer into the
picture, and movement is passed on as distances instead of positions. On Linux
the extension draws it and keeps it on the client's display with a barrier.

## Client

- Layout follows the size the window actually has, never the device model, so
  folding or unfolding an iPhone Duo resizes the remote display live.
  Panels: inner 1878x2670, outer 1398x2034, both up to 120 Hz.
- Trackpad: relative motion with acceleration, coalesced touches, tap, two-finger
  scroll with momentum, two-finger right click, drag lock, pinch. The cursor is
  drawn on the phone, so it moves without waiting for the network.
- User settings: resolution (match or fixed), scale, frame rate, bitrate, codec.
