# Left 4 Dead 2 for iPhone, iPad, iPhone Duo, and Mac

[![CI](https://github.com/NicholasDominici/l4d2-ios/actions/workflows/ci.yml/badge.svg)](https://github.com/NicholasDominici/l4d2-ios/actions/workflows/ci.yml)

Experimental native Apple Silicon static recompilation of **Left 4 Dead 2** (built on the `portal2-ios` / `source-recomp` toolchain) with Direct3D 9 on Metal graphics, high-speed in-app Steam library download with true iOS background downloads, a flat Left 4 Dead 2 iPhone & iPhone Duo DS-mode gamepad, and **Local Multiplayer Squad Co-op** so friends nearby can host and join together.

This is NOT an emulator. The Linux x86 binaries (`depot 554`) are statically lifted to C and compiled directly to native ARM64 machine code with Direct3D 9 translated to Metal (`libd3d9metal`). **No JIT or jailbreak is required.**

## What's Included

- **Local Multiplayer Squad Co-op (Nearby Friends)**:
  - Tap **`CO-OP`** on the gamepad deck (or **`SQUAD`** on the main menu) to host a local campaign or join friends nearby on the same Wi-Fi or via Apple Peer-to-Peer Wi-Fi (AWDL).
  - Automatic Bonjour (`_l4d2lan._udp.`) LAN game discovery, persistent player identity (`L4D2PlayerName` / local SteamID64), 1-tap Host / Join / Direct IP connect, and live player count badge on the `CO-OP` pill.
- **In-App Steam Login, High-Speed Background Downloader & Files Import**:
  - Sign in directly to Steam using your own owned copy of Left 4 Dead 2 (supports iOS Passwords / Face ID AutoFill, Steam Guard push/code approval, and second-device QR login).
  - Parallel chunk downloading + true iOS background downloads (`NSURLSessionConfiguration.backgroundSessionConfigurationWithIdentifier` / `nsurlsessiond`) with automatic SHA-1 resume and completion notifications so large depots finish even when the app is backgrounded or the screen locks.
  - Or import an existing Steam Linux install / `depot 554` folder directly from the iOS Files app with automatic on-device ELF preparation (`p2_elfprep`).
- **Native ARM64 + Metal Rendering (`libd3d9metal`)**:
  - Static x86 → C → ARM64 recompilation with Direct3D 9 on Metal (`mtld3d`), iOS-tuned memory caps, 60/120 Hz frame pacing, MetalFX upscaling, optional Apple Metal Performance HUD, and OpenGL ES 3 fallback (`gl4es`).
- **Flat Left 4 Dead 2 Touch Gamepad & iPhone Duo DS Mode**:
  - Non-skeuomorphic flat vector deck styled in Left 4 Dead 2's HUD green & nocturnal obsidian palette with real controller labels (`LT`, `RT`, `A`, `B`, `X`, `Y`, `CO-OP`, `≡`, `1`–`5` weapon slots + flashlight toggle) and generous open-center negative space that acts as a full-width Swipe-to-Look aim trackpad.
  - Dynamic left analog walk stick with linear Source move-response patching (`joy_response_move = 0`) and automatic non-destructive bind restoration so L4D2's `360controller.cfg` (`unbindall`) never breaks interact (`X` / `+use`), firing, reloading, crouch, jump, or weapon slots.
  - Full Bluetooth/USB controller support (DualSense, Xbox, Switch, MFi, 8BitDo) with automatic on-screen hide.

## Getting Your Own Left 4 Dead 2 Files

You must own **Left 4 Dead 2** (Steam AppID `550`) on Steam.

- **Option A (Easiest — In-App Steam Sign-In):** Open the app, sign into Steam (or scan the QR code from the Steam Mobile App), and let the background downloader fetch Left 4 Dead 2 + Linux `depot 554` directly from Valve's CDN.
- **Option B (Import from Files):** On PC/Mac open `steam://open/console` and run:
  ```text
  download_depot 550 554 6727840828467256899
  ```
  Transfer your Left 4 Dead 2 game data and `depot_554` folder to your device and import them in the **Files** tab.

## Building from Source (Apple Silicon Mac)

Requires an **Apple Silicon Mac** (macOS 15+), **Xcode** (iOS 17+ SDK; Xcode 27.1+ for iPhone Duo fold/hinge APIs), **Homebrew** (`cmake`, `ninja`, `xcodegen`), **Rust** ([rustup](https://rustup.rs)), and your Steam copy of Left 4 Dead 2 (`depot 554`).

```sh
sudo xcode-select -s /Applications/Xcode.app
brew install cmake ninja xcodegen
git clone https://github.com/NicholasDominici/l4d2-ios.git
cd l4d2-ios

# Build & sign for iOS device (ARM64 + Metal)
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  python3 tools/build_ios.py --game l4d2 --target device --release --deps deps/ios-deps/device

# Build for iPhone / iPhone Duo Simulator
python3 tools/build_ios.py --game l4d2 --target sim --release --deps deps/ios-deps/sim

# Archive & upload to TestFlight
python3 tools/archive_testflight.py --version 1.0 --build 3 --team <APPLE_TEAM_ID> --upload
```

### Testing & Publication Audit

Run the automated C, UBSan, Python, and publication-boundary checks (no game files required):

```sh
make build/abi-smoke && ./build/abi-smoke
make build/abi-smoke-ubsan && ./build/abi-smoke-ubsan
python3 -m unittest discover -s tests -p 'test_*.py'
python3 tools/audit_publication.py --staged --history
```

## Credits, Disclaimer, and License

Built on **[portal2-ios](https://github.com/NicholasDominici/portal2-ios)** and **[kanapitsas/source-recomp](https://github.com/kanapitsas/source-recomp)** (GNU GPL v3.0) by Raphaël Kanapitsas and contributors, along with **[mtld3d](https://github.com/athei/mtld3d)**, **[gl4es](https://github.com/ptitSeb/gl4es)**, **[SDL2](https://libsdl.org)**, **[FreeType](https://freetype.org)**, and **[Steamworks.NET](https://github.com/rlabrecque/Steamworks.NET)**.

**You must own Left 4 Dead 2 on Steam.** This repository contains only source code and build tools — no Valve binaries or game assets are included, and this project is not affiliated with Valve Corporation. Valve Corporation owns *Left 4 Dead 2*, *Portal 2*, *Half-Life 2*, and all game assets. Source code is licensed under **[GNU GPL v3.0](LICENSE)**.
