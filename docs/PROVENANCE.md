# Source provenance and publication boundary

This repository forks [kanapitsas/source-recomp](https://github.com/kanapitsas/source-recomp)
at commit `9b97ad0` (2026-12-06), preserving the upstream GNU GPL v3.0 license
([LICENSE](../LICENSE)), the full commit history, and the original upstream README
([README.upstream.md](../README.upstream.md)).

## Local additions on top of upstream `source-recomp`

- **Flat Portal 2 / Aperture Laboratories iPhone & iPhone Duo DS-mode gamepad**
  (`runtime/ios/p2_aperture_skin.h`, `runtime/ios/p2_aperture_skin.m`,
  `runtime/ios/touch_controls.m`, `runtime/ios/p2_layout.h`,
  `runtime/ios/scene_ios.m`, `runtime/ios/gl_ios.m`):
  - Pure 1:1 Portal 2 control layout (`BLUE`, `ORANGE`, `JUMP`, `USE`, smart hybrid
    tap-latch / hold `CROUCH`, `ZOOM`, `SAVE`, `PAUSE`) with an enlarged dynamic
    left analog walk stick, folded Duo cover camera-dot clearance, and right-half
    **trackball Swipe-to-Look** aiming (1:1 relative deltas, smoothstep acceleration,
    exponential flick inertia, touch-to-brake, and hidden look reticle in swipe mode).
  - Half-folded and portrait iPhone Duo DS Mode (`UIHingeInteraction` +
    `divisionRegionKind`) placing gameplay on the upper display and a flat midnight-slate
    Aperture Laboratories deck on the lower display, plus Custom Landscape Viewport
    scaling/offsetting, `DM_ROTATION`, External TV pad-only mode (`DmTVSceneDelegate`),
    and OpenGL ES mid-game resize proxy FBO blitting.
  - Native UIKit Page-Sheet Settings drawer (`runtime/ios/p2_settings_sheet.h`,
    `runtime/ios/p2_settings_sheet.m`) behind a movable top-center gear button,
    corner FPS + Metal/GL HUD (`runtime/ios/p2_fps_overlay.h`,
    `runtime/ios/p2_fps_overlay.m`), Metal Performance HUD toggle
    (`runtime/ios/metal_ios.h`, `runtime/ios/metal_ios.m`), CoreHaptics
    (`runtime/ios/p2_haptics.h`, `runtime/ios/p2_haptics.m`), and 100 Hz view-aligned
    gyro aiming (`runtime/ios/gyro_ios.h`, `runtime/ios/gyro_ios.m`).
- **Floating Save States dock & animations** (`runtime/ios/p2_savestates.h`,
  `runtime/ios/p2_savestates.m`, `runtime/ios/p2_savestates_view.h`,
  `runtime/ios/p2_savestates_view.m`, plus engine/capture hooks in
  `runtime/ios/game_state.c`, `runtime/d3d9.c`, `runtime/d3d9_bridge.h`,
  `runtime/ios/metal_ios.m`, `runtime/ios/gl_ios.m`):
  - 8 persistent save-state slots backed by native Source Engine `.sav` files
    dispatched cleanly at frame boundaries via `VEngineClient015::ClientCmd_Unrestricted`
    and paired with 16:9 JPEG screenshots captured from Metal (`GetFrontBufferData`)
    or OpenGL ES (`glReadPixels`).
  - Frosted-glass floating bottom dock anchored to the live game viewport (staying
    on the upper screen in Duo DS Mode), iOS screenshot swoop animation on save,
    Siri-palette chromatic Metal ripple transition on load, long-press Overwrite/Delete
    context menu, and full physical controller navigation (`L2+R2+Options` /
    `L1+R1+Options`).
- **Community sideload packaging & publication safety** (`tools/package_ipa.py`,
  `tools/build_ios.py`, `setup.sh`, `ios/main_ios.c`, `ios/signing/sign.py`,
  `tools/audit_publication.py`, `tests/test_sideload_packaging.py`):
  - `--unsigned` / `--ipa` support producing slim ZIP32 IPAs with
    `com.apple.developer.kernel.increased-memory-limit` embedded ad-hoc on the
    Mach-O executable (no `_CodeSignature` or `embedded.mobileprovision`), companion
    data export (`game/`, `prep/`, `linux/`), and a native missing-data alert if
    launched before copying game files into the Files app.
  - Automated `tools/audit_publication.py` check run in GitHub Actions CI.

## Upstream attribution

The static x86-to-C lifter, ELF module preparation, native POSIX/pthreads/SDL/GL/D3D9/Steam
runtime, Portal 2 / Half-Life 2 / Portal / Portal Stories: Mel profiles, macOS Natif
Installer, and iOS build/signing foundation originate in
[kanapitsas/source-recomp](https://github.com/kanapitsas/source-recomp) by Raphaël
Kanapitsas and contributors, along with its upstream libraries (`mtld3d`, `gl4es`,
`SDL2`, `FreeType`, `Steamworks.NET`, and `MacNativeGames`).

## Publication boundary

This repository is strictly source-only: it contains no Valve binaries, VPK/BSP/audio
assets, generated C files, compiled apps or IPAs, saves, provisioning profiles,
signing certificates, or personal identifiers. Every player builds their personal app
locally from their own Steam copy of the game.
