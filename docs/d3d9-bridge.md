# Direct3D 9 bridge (native renderer, default)

The Linux releases of Portal 2 and Half-Life 2 ship two renderers: `shaderapidx9.so` + `libtogl.so`
(Direct3D 9 translated to OpenGL) and `shaderapivk.so`,
selected with `-vulkan`, which expects DXVK (`libdxvk_d3d9.so`). Its only
graphics imports are `Direct3DCreate9` (Portal 2) and `Direct3DCreate9Ex`
(Half-Life 2). Instead of recompiling DXVK, the runtime forwards the guest's
Direct3D 9 COM calls to a **native arm64 Direct3D 9 implementation**,
`libd3d9.dylib` (or `libd3d9metal.dylib`), built separately (from mtld3d). It is the default
renderer whenever that library is found and initializes; without it
everything stays on OpenGL.

The library is [mtld3d](https://github.com/athei/mtld3d) (zlib licence) by
Alexander Theissen, built without Wine. The bridge takes two builds of it,
told apart by their exports when the library is loaded (see
[Two library ABIs](#two-library-abis)): upstream's own native
`libd3d9.dylib` (macOS 26 and newer only), which setup.sh builds and the Mac
app ships, and the fork's `libd3d9metal.dylib` (a native host linkage with a
host table, see
[athei/mtld3d#1193](https://github.com/athei/mtld3d/issues/1193)), which the
iPhone app links, and the Mac app uses on older macOS or from today's
prebuilt download.
Designed on 29 October 2026, in game since 30 October. On macOS
(laser_over_goo, 2560×1440, MSAA 4, `tools/bench_renderer.py`) it ran at
**122 fps against 81** for OpenGL, and the map loaded in 13 s instead of 25 s;
on an iPhone 15 Pro Max, **71–77 against 60 fps**, linked statically
(`tools/build_ios.py --d3d9metal`, `RT_D3D9METAL_STATIC`, chosen in the
Settings page; see [ios.md](ios.md#metal-renderer-default)). Source may call
Direct3D from its material system thread (`mat_queue_mode`): the bridge
relies on the guest gate, so calls are serialized, but the library sees them
from different host threads.

## Using it

`./setup.sh` does all of this. With Rust 1.100+ installed, on macOS 26 and
newer, it fetches a pinned commit of upstream mtld3d main (`MTLD3D_REV`) into
`deps/mtld3d` and builds `libd3d9.dylib` as upstream's `make native-d3d
PROD=1` does:

```sh
cd deps/mtld3d/windows && env -u MTLD3D_PERF MTLD3D_NATIVE_D3D=1 \
    CARGO_TARGET_DIR=target/native CFLAGS=-DNDEBUG CXXFLAGS=-DNDEBUG \
    cargo rustc --profile production -p d3d9 --target aarch64-apple-darwin \
    -- -C link-arg=-Wl,-install_name,@rpath/libd3d9.dylib
# -> target/native/aarch64-apple-darwin/production/libd3d9.dylib
```

On older macOS, and for the iPhone app (`--ios`), it fetches the fork's
native host branch (`MTLD3D_FORK_REV`) into `deps/mtld3d-native` and builds
`libd3d9metal` (Rust 1.99+ is enough for the fork). Without Rust, or when
the macOS library could not be fetched or built, it uses the prebuilt
library from the host-library download when that was built from one of
those two commits: upstream's `libd3d9` on macOS 26 and newer, else the
fork's `libd3d9metal` (`host-deps-2` holds both, with `mtld3d_rev` and
`mtld3d_fork_rev` in its manifest; the older `host-deps-1` held only the
fork's). It records the library in `config/local.json`
(`d3d9metal_dylib`) and bundles it into the app under its own name;
`P2_NO_METAL=1` skips it.
By hand, follow the [manual build](usage.md#manual-build) after setting
`d3d9metal_dylib` (or `P2_D3D9METAL=/path/to/libd3d9.dylib` on
`run_game.py`): `gameprep.py` prepares `shaderapivk.so`, which shifts the
module bases, so a full `build_game.py` follows it.

- By default the runtime loads and initializes the library
  (`d3d9metal_init` for the fork) before the game starts and adds `-vulkan` only if that
  succeeds; otherwise the game stays on OpenGL and the log says why.
  `P2_RENDERER=opengl` forces OpenGL; `P2_RENDERER=d3d9` (or `metal`) makes a
  missing library an explicit message. A library that fails to load prints
  `d3d9: dlopen <path>: <dlerror reason>`. Passing
  `-vulkan` yourself forces the path (and `Direct3DCreate9` returns NULL if
  the library is missing or refuses to initialize: the game reports "Failed
  to create D3D9!").
- Library lookup (macOS; the iOS app links the fork statically): `P2_D3D9METAL`, then `<exe>/../Frameworks/libd3d9metal.dylib`
  (macOS app), `<exe>/Frameworks/` (iOS app), `<exe>/libd3d9metal.dylib`
  (e.g. `build/`), then `libd3d9.dylib` in the same three directories.
  `P2_D3D9METAL` may name either build. `tools/make_app.py` copies it into the app's
  `Contents/Frameworks`, under its own name, when `config/local.json` has
  `"d3d9metal_dylib": "/path/to/libd3d9.dylib"` (it links only system
  frameworks), and removes a library of the other name.
- From the app: the bundled library is used by default; `P2_RENDERER=opengl
  ~/"Applications/Portal 2 Natif.app/Contents/MacOS/launcher"` forces OpenGL
  (`Half-Life 2 Natif.app` likewise).
- `P2_D3D9_VENDOR_ID` / `P2_D3D9_DEVICE_ID` (hex): PCI ids handed to the
  library for `D3DADAPTER_IDENTIFIER9` (default NVIDIA `10de` / `0000`; Source
  keys vendor-specific paths on them, and with Apple `106b` it turns off the
  shadow depth textures of dynamic lights, issue #20). Whether
  `dxsupport.cfg` picks other NVIDIA-specific defaults that hurt on Apple GPUs
  is not checked; on Half-Life 2 the NVIDIA id costs nothing measurable. `P2_D3D9_CACHE`: shader/PSO cache
  directory (default `<user_dir>/d3d9metal-cache`).
- Memory caps: before `d3d9metal_init` the runtime puts
  `memory.pageboxPoolCapMB=64;memory.vbibRetentionCapMB=192;memory.vramBudgetMB=1024`
  in front of `MTLD3D_CONFIG` (keys you set there come later and win).
  mtld3d's defaults (128 MiB recycle pool, 512 MiB VB/IB retention, no
  advertised-VRAM ceiling on a 64-bit build) target a 2-4 GiB 32-bit process;
  here VB/IB backings, texture staging mirrors and that pool all live in the
  ~1.2 GiB of guest address space the game also uses. The values are
  estimates, not measured in game.
- Display modes: the library enumerates the modes SDL reports to the game
  (desktop mode first, in game pixels, below the notch), read once at
  initialization. When the game has not started SDL video yet (the
  `P2_RENDERER` path), SDL video is initialized just long enough to read them.
- Missing indirect roots in the new module trap with their address, like any
  other: `P2_RENDERER=d3d9 python3 tools/discover_game.py [--game hl2]` adds them to
  the game's roots file (`config/game-roots.json`, `config/hl2-roots.json`).

## Two library ABIs

The bridge looks at the loaded library's exports: `d3d9metal_init` means
the fork, `Direct3DCreate9` without `d3d9metal_init` means upstream. The
`d3d9: … ready (…)` line says which.

| | Fork (`libd3d9metal`) | Upstream (`libd3d9`, mtld3d main) |
|---|---|---|
| Entry points | `d3d9metal_init(host)`, `d3d9metal_Direct3DCreate9`, `Direct3DCreate9Ex` | `Direct3DCreate9`, `Direct3DCreate9Ex` |
| HWND handed over | the `SDL_Window*`; the layer comes from `host->metal_layer` | the window's `SDL_MetalView` (an `NSView*`); the library adds its own Metal subview |
| Settings | host table (vendor id, cache dir, display modes) and `MTLD3D_CONFIG` | `MTLD3D_CONFIG` (or `mtld3d.conf` next to the executable) only |
| Guest lock | the library releases it around its waits (`blocking_begin/end`) | the bridge releases it around every library call |
| Lock pointers | `alloc_app` memory, already in guest memory | the library's own memory, aliased into guest memory |
| iOS | yes (linked statically) | no (no iOS build upstream) |

With the upstream library:

- Settings: the runtime puts these keys in front of `MTLD3D_CONFIG` before
  the first `Direct3DCreate9` (a key you set there comes later and wins):
  the same memory caps as the fork; `adapter.spoof=nvidia`, the counterpart
  of the fork's vendor id (issue #20); `log.dir=<user_dir>/d3d9metal-logs`,
  since mtld3d logs next to the executable by default, which may be inside
  a signed app; and `shaderCache.enable=false` when the executable is inside
  a `.app` bundle, with a line on stderr, since upstream writes
  `mtld3d_shaders.bin` next to the executable and has no key to move it.
  Outside an app (`build/`) the cache stays on (`tools/bench_renderer.py`
  deletes that file next to its binary for a cold round). `P2_D3D9_VENDOR_ID` maps
  to the spoofs upstream knows: `10de` to `nvidia`, `1002` to `amd`,
  anything else to `none` (the real Apple identity); `P2_D3D9_DEVICE_ID`
  and `P2_D3D9_CACHE` have no upstream counterpart.
- HDR: upstream adds its own Metal view inside SDL's and, on a display with
  EDR headroom, presents in HDR by default (`color.hdr.enable = true`: the
  SDR picture is tone-mapped up, its whites reach the display's headroom).
  The fork's native build always stays SDR in the host's layer, so the game
  looks brighter on upstream. The bridge keeps upstream's default;
  `MTLD3D_CONFIG="color.hdr.enable=false"` turns it off.
- Fullscreen: upstream refuses `Windowed = FALSE` (the host owns
  fullscreen). The bridge creates or resets such a device windowed, with
  `FullScreen_RefreshRateInHz` 0, and writes back the `Windowed` and refresh
  rate the game asked for; the window itself goes fullscreen through SDL, as
  on OpenGL. `CreateDeviceEx` and `ResetEx` then get no
  `D3DDISPLAYMODEEX` (upstream's `ResetEx` refuses a windowed request that
  names a mode; the `fsmode` kind in `tools/gen_d3d9.py`). The state the
  game asked for is kept per device and per additional swap chain;
  `GetPresentParameters` on the implicit swap chain reads its device's
  (through `GetDevice`). The gamma ramp then goes to the SDL window (see
  `SetGammaRamp` below).
- Guest lock: upstream's `CreateDevice`, `Reset`, `CreateAdditionalSwapChain`
  and the device's last `Release`, called off the main thread, wait for the
  main thread to do AppKit work. Here the main thread is a guest thread
  that takes the guest lock, so every call into the library is made with
  the guest lock released (`D3D9_HOST` in `d3d9_bridge.h`, emitted by
  `tools/gen_d3d9.py` and used by the hand-written methods). Bridge state
  (proxy table, event queries, lock aliases) is only touched before and
  after a call, never across one: `d3d9_proxy` looks its entry up again
  after the `GetType` call that types an abstract resource. `Release` marks
  the root of the group a final `Release` would destroy (a texture and its
  levels, an object and its other interface pointers), and `d3d9_proxy` and
  the `IUnknown` identity lookup wait while an entry or one of its
  ancestors is marked: a final `Release` lets the library reuse any address
  of the group. The requested fullscreen state is published only when the
  call succeeds. The F3 overlay counts its frame under the guest lock and
  draws without it. Calls are then
  no longer serialized by the guest lock: the library serializes them on a
  device created with `D3DCREATE_MULTITHREADED`, and whether Source sets
  that flag is not checked.
  Native plugins (`native_plugin.c`) still run with the guest lock held.
- Lock memory: `Lock`/`LockRect`/`LockBox` return the library's own
  memory, outside the guest window, until upstream accepts a host-supplied
  range ([athei/mtld3d#1248](https://github.com/athei/mtld3d/issues/1248)).
  `runtime/d3d9_lock.c` maps the host pages covering the locked area into
  guest memory with `vm_remap(copy = FALSE)`: the same physical pages, so
  game writes, GPU reads and library readbacks see each other without a
  copy. The area is sized from the lock's range, or from `GetDesc` /
  `GetLevelDesc` (format, block size, rectangle or box) with upstream's
  layout (`texture_staging::level_lock_layout`): ATI2 `LockRect` and `LockBox` are one
  byte per texel over texel rows; NV12/YV12 hold `ceil(height / 2)` chroma
  rows after the luma plane at the same pitch, and a sub-rectangle runs to
  the end of that allocation. An alias lives until the last `Unlock` of its
  subresource, or the object's last `Release` (texture levels retired with
  their container included). A level locked through its texture and
  unlocked through its surface (or the reverse) is the same subresource:
  the unmatched `Unlock` finds it through the container the bridge
  recorded and `GetSurfaceLevel` / `GetVolumeLevel` / `GetCubeMapSurface`. On the perf/lock-remap
  prototype this cost 3.6 % against `alloc_app` (laser_over_goo, 1440p
  MSAA 4: about 17 000 locks a second at 3.2 µs each).
- Known risk, not handled: upstream's `CreateDevice`, `Reset` and
  `CreateAdditionalSwapChain`, called off the main thread, hold the
  device's API mutex while they wait for the main thread. If the main guest
  thread then calls into the same device, it blocks on that mutex and both
  wait forever, guest lock or not. Whether Portal 2 can do this cannot be
  told from this repository (the engine is only here as the lifted binary).
  What is known: `Present` runs on the material system thread under
  `mat_queue_mode` (see [native-plugins.md](native-plugins.md#hooks));
  as we recall the Source SDK 2013 shader API (not this game's code, and
  not checked here), a mode change resets the device from the main thread
  after forcing the material system single threaded, which upstream runs
  on the spot; recovery from a device that is not reset starts in the
  queued `Present` path, on the material system thread, while the main
  thread may still create resources. That would be the deadlock case. Upstream
  reports `D3DERR_DEVICENOTRESET` only after a failed `Reset` or a failed
  back buffer resize, so that path should be rare. `CreateAdditionalSwapChain`
  is a tools path (Hammer), not used in game as far as we know.
  The bridge's own waits have the same root cause. `find_settled` and the
  `IUnknown` identity lookup wait for a marked `Release` by spinning with
  `sched_yield` (guest lock released), without running the main thread's
  queue. If a worker holds the device mutex while it waits for the main
  thread (`Reset`, `CreateAdditionalSwapChain`), a second worker can mark
  a group root and then block in its `Release` on that mutex (a non-final
  `Release` is enough). The main thread, looking up an object of that group,
  then spins forever and never runs the first worker's main-thread work.
  Running the main queue while waiting looks possible: upstream reaches the
  main thread with `dispatch_sync_f` on the main queue (`run_on_main_thread_sync`
  in `unix/unix/src/metal/macdrv.rs`), and on the host main thread a
  `CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0, true)` in the wait loop
  would drain it. That run loop also delivers AppKit events to SDL in the
  middle of a guest call, so it is not done here. It would not help when
  the main thread blocks on the device mutex itself, the case above.
- What the upstream library does not get from the runtime: the display
  modes (it enumerates CoreGraphics modes itself, see below), the shader
  cache inside an app (off, see above), and the device id.
- Display modes differ: the fork receives SDL's modes, below the notch
  (`rt_sdl_notch_height` in `sdl_video.c`: a fullscreen SDL window on a
  notched MacBook only gets the area below the menu bar). Upstream lists
  CoreGraphics modes, full panel height: on a 14-inch MacBook Pro the
  adapter mode reads 3024x1964, where SDL's desktop mode is announced shorter.
  A fullscreen mode picked from that list may not match the window SDL
  gives; not tried in game.

## How it works

- `launcher.so -vulkan` creates its window with `SDL_WINDOW_VULKAN` and no GL
  context. `sdl_video.c` turns that into `SDL_WINDOW_METAL` and creates an
  `SDL_MetalView` on the main thread; its `CAMetalLayer` is handed to the
  fork library through `D3D9MetalHost.metal_layer`, the view itself to the
  upstream library as the HWND (`rt_sdl_metal_view`). The library sets the layer's
  `drawableSize` itself (bounds × contentsScale) and resamples a back buffer
  of another size at present.
- `Direct3DCreate9` (shim in `runtime/d3d9.c`) loads the library, calls
  `d3d9metal_init` with the host services (fork) or sets `MTLD3D_CONFIG`
  (upstream), then wraps the returned `IDirect3D9*`.
- Guest proxies are 16 bytes on the guest heap: `{guest vtable, tag, u64 host
  pointer}`. Each vtable slot is a dynamic import address
  (`"IDirect3DDevice9::SetRenderState"`); after the first call the import
  route goes straight to the thunk (no name lookup, no mutex). One proxy per
  host interface pointer, found through a hash table; it is freed when
  `Release` returns 0. COM identity: `QueryInterface(IID_IUnknown)` (and
  `GetContainer` with it) returns the proxy recorded for the host IUnknown
  pointer the first time, so it stays the same whichever interface is asked;
  another interface pointer of the same object obtained by `QueryInterface`
  shares its count and is retired with it. All bridge state is touched with
  the guest gate held.
- `tools/gen_d3d9.py` generates the thunks for every d3d9 interface,
  D3D9Ex included, in `d3d9.h` order, from the explicit `SIGNATURES` table in
  the script (the authoritative list of interfaces and methods).
  Every pointer parameter has a rule: in place (same layout on i386 and
  arm64), interface in/out, HWND, present parameters, lock results, shader
  tokens, vertex declarations. `P2_D3D9_HEADER=/path/to/d3d9.h python3 -m
  unittest discover -s tests -p test_gen_d3d9.py` checks names, order, arity
  and IIDs against an official header (verified against DXVK's native one).
- Translated structures (i386 → arm64): `D3DPRESENT_PARAMETERS` (56 → 64
  bytes, HWND at 0x1c → 0x20), `D3DADAPTER_IDENTIFIER9` (1100 → 1104),
  `D3DDEVICE_CREATION_PARAMETERS` (16 → 24), `D3DLOCKED_RECT` (8 → 16),
  `D3DLOCKED_BOX` (12 → 16). Offsets are `_Static_assert`ed in `d3d9.c`.
- Not bridged (logged once, `E_NOTIMPL` or 0): `RegisterSoftwareDevice`,
  `GetAdapterMonitor`, `DrawRectPatch`, `DrawTriPatch`, `GetDC`, `ReleaseDC`,
  `SetPrivateData` with `D3DSPD_IUNKNOWN`, `CheckResourceResidency`,
  `GetPresentStats` (`D3DPRESENTSTATS` holds 64-bit counters aligned
  differently on i386), `QueryInterface` for interfaces outside d3d9.
- `pSharedHandle`: on an extended device, a single-level `SYSTEMMEM`
  texture or offscreen plain surface takes "user memory": the guest HANDLE
  holds the guest address of the pixels, handed to the library as a host
  pointer in a 64-bit HANDLE. Half-Life 2's shaderapivk.so creates its
  upload sources this way before `UpdateSurface` (HDR sky faces, fonts...).
  Every other handle (shared resources) is still passed as NULL.
- Event queries (`D3DQUERYTYPE_EVENT`): an event issued before a Present
  that has since finished reads as reached, even while the library still
  answers `S_FALSE`. Source's frame sync waits each frame for the event of
  the previous one, sleeping 1 ms per poll; libd3d9metal submits a frame at
  Present and signals the event once the frame has run, so the CPU and GPU
  took turns (HL2 on Metal: 83 → 118 fps). Safe for Source because
  shaderapivk only creates event queries for that sync (two queries, plus a
  support probe released at once), never to guard buffer reuse; it assumes
  one device (the Present counters are process-wide).
  `P2_D3D9_STRICT_EVENTS=1` restores the library's answer. Portal 2 goes
  through the same path.
- D3D9Ex: `Direct3DCreate9Ex` calls the export of the same name in the native
  library (optional: without it, `D3DERR_NOTAVAILABLE`). `IDirect3D9Ex`,
  `IDirect3DDevice9Ex` and `IDirect3DSwapChain9Ex` are bridged; Half-Life 2
  needs them (Portal 2 only uses `Direct3DCreate9`).
- `SetGammaRamp`: Direct3D 9 (and libd3d9metal) applies a gamma ramp only to
  a fullscreen device. For a windowed device the bridge also sends it to the
  SDL window (`SDL_SetWindowGammaRamp`, as the OpenGL path does), so the
  Brightness slider works. The identity ramp leaves the display alone, and
  going back to it restores the display's own ramp.

## What the fork library must do (beyond `runtime/d3d9/d3d9metal.h`)

1. Export `d3d9metal_init` and `d3d9metal_Direct3DCreate9` with C linkage.
   mtld3d copies the host table (only `cache_dir` and `modes` are borrowed;
   both stay valid) and refuses a second `d3d9metal_init`.
2. Implement the full `IDirect3D9`/`IDirect3DDevice9`/resource vtables in
   `d3d9.h` order with the arm64 ABI and DXVK-native type sizes (DWORD 32
   bits, HWND 64 bits). Any slot may be called; unimplemented ones should
   return `E_NOTIMPL`, never crash.
3. Treat HWND as a host `SDL_Window*` and get the layer from `metal_layer`
   (it may be called from any thread; the view already exists). mtld3d sets
   `drawableSize` from the layer's bounds and resamples the back buffer.
4. Return from `Lock`/`LockRect`/`LockBox` only pointers into memory from
   `alloc_app` (16 KiB pages, zeroed; usable with
   `newBufferWithBytesNoCopy`). Guest address space for it is ~1.2 GiB
   (0x21000000-0x70000000, shared with the game's own mmaps): prefer staging
   allocated per lock, or for dynamic/managed resources only. mtld3d's own
   threads read and write these blocks at any time, so each stays mapped at
   its address until `free_app`: `rt_mmap` never hands out a range that
   overlaps a live mapping, and the guest only learns these ranges through
   Lock pointers (it would have to `munmap` or `MAP_FIXED` over a pointer it
   was given, which d3d9 code does not do). `alloc_app` and `free_app` take
   the guest gate, so the library must not call them while holding a lock a
   guest thread can wait on outside `blocking_begin/end`.
5. Wrap every potentially long wait (`nextDrawable`, fences, readback, vsync,
   `GetData` with `D3DGETDATA_FLUSH` spinning) in `blocking_begin` /
   `blocking_end`, and touch no guest memory in between. mtld3d brackets
   nearly every call into its Metal runtime this way and never nests the
   pair; the runtime's implementation tolerates nesting.
6. `Release` returns the true remaining count (0 = destroyed). Texture
   levels, cube faces and volume levels must forward AddRef/Release to their
   container (d3d9 semantics): a level reaching 0 retires the container and
   all its levels, and the container reaching 0 retires its levels. Back
   buffers may keep their own count; they are retired with the device or
   swap chain that returned them. A host address reused by a new object
   of another type gets a new proxy. `QueryInterface` must answer for every
   d3d9 IID the object implements (the bridge uses it to type an object
   returned as `IUnknown`, e.g. a back buffer's swap chain container).
7. Fill `D3DADAPTER_IDENTIFIER9.VendorId/DeviceId` from `host->vendor_id` /
   `device_id`; honour `D3DPRESENT_PARAMETERS` write-back (e.g.
   `BackBufferCount` 0 → 1) as d3d9 does.
8. Answer `CheckDeviceFormat` honestly: `shaderapivk.so` contains the
   FOURCC codes `INTZ`, `DF24`, `DF16`, `RAWZ`, `NULL`, `ATI1`, `ATI2` and
   `ATOC` (found in its binary; which ones it actually requests is not
   checked), and it logs "D3DQUERYTYPE_EVENT not available on this driver"
   when event queries are missing. mtld3d (feat/native-host, d23f7dea) on an
   Apple M3 Pro, adapter format X8R8G8B8:

   | Format | Usage / type | Answer |
   |---|---|---|
   | INTZ, DF24, DF16 | depth-stencil texture | supported |
   | RAWZ | depth-stencil texture | not supported |
   | NULL | render-target surface | not supported (not implemented) |
   | ATI1, ATI2 | texture | not supported |
   | ATOC | surface | supported |
   | `D3DQUERYTYPE_EVENT` | `CreateQuery` | supported |

## Tests

- `make build/abi-smoke && ./build/abi-smoke`: the bridge against a fake
  library (`tests/checks_d3d9.c`), including COM identity across distinct
  interface pointers.
- The upstream ABI against fake libraries: detection from exports, the
  `MTLD3D_CONFIG` keys, the guest lock released around every call (a fake
  `CreateDevice` waits for a thread that takes the guest lock, as libd3d9
  waits for the main thread), Lock aliasing (sizes of DXT, ATI2 and
  NV12 areas, cross-interface `Unlock`, release with the group), the
  fullscreen state per device and swap chain with no mode passed on, and
  final `Release` races on an object and on its texture levels.
- With the real library:
  `P2_D3D9METAL=…/mtld3d/native/target/release/libd3d9metal.dylib ./build/abi-smoke`
  (or upstream's `libd3d9.dylib`)
  also runs `d3d9_bridge_against_real_native_library`: the guest thunks
  against mtld3d with no window (offscreen `CAMetalLayer` for the fork, an
  `NSView` outside any window for upstream), the guest gate
  held like a game thread. It prints the table above, draws a vs_2_0/ps_2_0
  triangle, reads it back with `GetRenderTargetData` + `LockRect` from guest
  memory, presents and releases everything to 0. Skipped without the
  variable.

## Not verified

- The upstream library in game: only `abi-smoke` against it (offscreen
  view, main thread) has run. Not checked: what Portal 2 and Half-Life 2
  pass for `Windowed`; mouse events through upstream's subview (a plain
  `NSView` added inside SDL's Metal view); the back buffer following the
  view's size in Retina pixels where the runtime chose a window scale of 1;
  and `CreateDevice` or `Reset` from a thread other than the main thread.
  The F3 overlay saves and restores the viewport, render target and two
  render states around its `Clear` without the guest lock: another thread
  calling into the same device during `Present` could see the overlay's
  values or have its own overwritten (D3D9 does not allow that without
  `D3DCREATE_MULTITHREADED` anyway).
- Retina: `metal_layer` reports the game's back buffer size (window points ×
  window scale), the same rule as the OpenGL path; mtld3d resamples to the
  layer's bounds × contentsScale if they differ. Fullscreen in Retina is not
  verified.
