# DroidCast

Native iOS (SwiftUI) app to mirror and control Android devices over LAN using pure Swift **ADB over Wi-Fi** + **scrcpy-server v2.7** (hardware-accelerated H.264 decoding via `AVSampleBufferDisplayLayer`).

## Features
- **LAN Discovery**: Automatic Bonjour/mDNS discovery (`_adb._tcp`, `_adb-tls-connect._tcp`) + manual `IP:Port` connection & saved devices.
- **Hardware-Accelerated Mirroring**: Low-latency H.264 decoding via `VideoToolbox` / `AVSampleBufferDisplayLayer`.
- **Full Touch & Navigation Control**: Tap, drag, long-press, Back, Home, Recents, Volume +/-, Screen Off/On, Rotate, Expand Notifications, Power.
- **Text Input & Two-Way Clipboard**: ASCII direct key injection, Unicode/Chinese input via `set_clipboard + paste`, and two-way clipboard sync.
- **LAN File Transfer**: Browse `/sdcard`, upload files from iPhone to Android, and download files from Android to iPhone via ADB `sync:`.

## Android Setup
1. Enable **Developer Options** on your Android device.
2. Enable **Wireless debugging** (or **Network ADB debugging**, or run `adb tcpip 5555` over USB once).
3. Open **DroidCast** on iOS, select your discovered device (or tap `+` to enter `IP:5555`), and accept the RSA debugging prompt on Android.

## Installing the IPA
Download `DroidCast.ipa` from [GitHub Releases](../../releases) or the Actions workflow artifacts, then sideload via **TrollStore**, **AltStore**, **SideStore**, or **Sideloadly**.
