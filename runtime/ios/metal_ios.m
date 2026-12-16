// Rendu Direct3D 9 natif sur iOS (P2_RENDERER=d3d9, runtime/d3d9.c) : ce que
// l'app iOS fait autour de libd3d9metal, liée statiquement (tools/build_ios.py
// --d3d9metal).
// - Au lancement (ios/main_ios.c) : appareil Metal capable (textures BC, que
//   Source utilise partout et que mtld3d crée sans solution de repli), sinon
//   retour à OpenGL ; cache des nuanceurs dans Library/Caches ; cadence
//   plafonnée comme en OpenGL (P2_IOS_MAX_FPS, 60 par défaut, et économie
//   d'énergie : power_ios.m).
// - À la création de la vue Metal (runtime/sdl_video.c) : échelle de rendu de
//   l'app (P2_IOS_RENDER_SCALE) au lieu de l'échelle native que SDL donne à la
//   couche, pour que mtld3d (taille du drawable = bounds × contentsScale)
//   présente une image de la taille du tampon arrière du jeu, sans
//   rééchantillonnage ; fréquence d'affichage demandée comme en OpenGL.
// - À chaque Present : compteur d'images (rt_ios_frames), lu par le compteur
//   affiché et par les tapes au dos (clic tenu au moins deux images) ; la
//   cadence P2_FRAME_LOG est comptée par runtime/d3d9.c lui-même.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <Metal/Metal.h>
#import <UIKit/UIKit.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "d3d9_bridge.h"
#include "metal_ios.h"
#include "p2_savestates.h"
#include "power_ios.h"
#include "settings.h"

extern _Atomic unsigned long rt_ios_frames;   // gl_ios.m
float rt_ios_render_scale(void);                    // sdl_ios.m
void rt_ios_view_set_scale(void *uiview, float wanted); // sdl_ios.m
void rt_ios_request_frame_rate(void);  // gl_ios.m

int rt_renderer_request(const char *value);   // runtime/d3d9.c
_Atomic int rt_ios_metal_active;   // une image présentée par Direct3D 9 (compteur : « METAL »)
static void presented(void) { ++rt_ios_frames; rt_ios_metal_active = 1; }

typedef struct {
    uint32_t Format, Type, Usage, Pool, MultiSampleType, MultiSampleQuality, Width, Height;
} P2D3DSurfaceDesc;

static void before_present_capture(void *device) {
    if (!device || !p2_ss_capture_wanted()) return;
    void *back = NULL;
    typedef int32_t (*GetBackBufferFn)(void *, uint32_t, uint32_t, uint32_t, void **);
    typedef int32_t (*GetDescFn)(void *, P2D3DSurfaceDesc *);
    typedef int32_t (*CreatePlainFn)(void *, uint32_t, uint32_t, uint32_t, uint32_t, void **, void *);
    typedef int32_t (*GetFrontFn)(void *, uint32_t, void *);
    typedef int32_t (*LockRectFn)(void *, D3d9HostLocked *, const void *, uint32_t);
    typedef int32_t (*UnlockRectFn)(void *);
    typedef uint32_t (*ReleaseFn)(void *);

    GetBackBufferFn get_bb = (GetBackBufferFn)D3D9_VTBL(device)[D3D9_SLOT_IDirect3DDevice9_GetBackBuffer];
    if (get_bb(device, 0, 0, 0 /* D3DBACKBUFFER_TYPE_MONO */, &back) < 0 || !back) return;

    P2D3DSurfaceDesc desc = {0};
    GetDescFn get_desc = (GetDescFn)D3D9_VTBL(back)[D3D9_SLOT_IDirect3DSurface9_GetDesc];
    int32_t hr = get_desc(back, &desc);
    ((ReleaseFn)D3D9_VTBL(back)[D3D9_SLOT_IUnknown_Release])(back);
    if (hr < 0 || desc.Width == 0 || desc.Height == 0) return;

    // mtld3d backbuffer_surface_format is always D3DFMT_A8R8G8B8 (21) or D3DFMT_X8R8G8B8 (22).
    uint32_t fmt = (desc.Format == 21u) ? 21u : 22u;
    void *sys = NULL;
    CreatePlainFn create_plain = (CreatePlainFn)D3D9_VTBL(device)[D3D9_SLOT_IDirect3DDevice9_CreateOffscreenPlainSurface];
    if (create_plain(device, desc.Width, desc.Height, fmt, 2u /* D3DPOOL_SYSTEMMEM */, &sys, NULL) < 0 || !sys) return;

    GetFrontFn get_front = (GetFrontFn)D3D9_VTBL(device)[D3D9_SLOT_IDirect3DDevice9_GetFrontBufferData];
    if (get_front(device, 0, sys) >= 0) {
        D3d9HostLocked lr = {0};
        LockRectFn lock_rect = (LockRectFn)D3D9_VTBL(sys)[D3D9_SLOT_IDirect3DSurface9_LockRect];
        if (lock_rect(sys, &lr, NULL, 0x10u /* D3DLOCK_READONLY */) >= 0 && lr.pBits && lr.Pitch >= (int32_t)(desc.Width * 4u)) {
            p2_ss_capture_submit_rgba((const uint8_t *)lr.pBits, (int)desc.Width, (int)desc.Height, lr.Pitch, 0, 1);
            ((UnlockRectFn)D3D9_VTBL(sys)[D3D9_SLOT_IDirect3DSurface9_UnlockRect])(sys);
        }
    }
    ((ReleaseFn)D3D9_VTBL(sys)[D3D9_SLOT_IUnknown_Release])(sys);
}
// libd3d9metal.a n'est liée dans l'exécutable qu'avec tools/build_ios.py
// --d3d9metal, qui définit alors RT_D3D9METAL_STATIC pour ce fichier (et pour
// runtime/d3d9.c). Sans elle, annoncer Metal ferait retomber src/main.c sur
// OpenGL avec un message trompeur.
#ifdef RT_D3D9METAL_STATIC
static int d3d9metal_linked(void) { return 1; }
#else
static int d3d9metal_linked(void) { return 0; }
#endif

int rt_ios_metal_usable(char *why, size_t size) {
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (!device) { snprintf(why, size, "no Metal device"); return 0; }
    // Textures BC (DXT1/3/5) : Source n'a pas d'autre format pour ses textures
    // compressées, et mtld3d les crée telles quelles.
    if (!device.supportsBCTextureCompression) { snprintf(why, size, "%s: no BC texture compression", device.name.UTF8String); return 0; }
    snprintf(why, size, "%s, BC textures, %.0f MiB recommended working set", device.name.UTF8String,
             (double)device.recommendedMaxWorkingSetSize / (1024.0 * 1024.0));
    return 1;
}

// Clés MTLD3D_CONFIG propres à iOS, devant celles de l'utilisateur (la
// dernière gagne ; runtime/d3d9.c ajoute ensuite ses plafonds mémoire devant).
// present.maxFps : lu une fois par mtld3d à son initialisation (sa config est
// figée ensuite), d'où l'économie d'énergie appliquée au lancement seulement.
// render.scale (réglage « Upscaling (MetalFX) », P2_IOS_UPSCALE) : la scène est
// rendue à cette fraction du tampon arrière du jeu, lui-même à l'échelle de
// Résolution (P2_IOS_RENDER_SCALE), puis agrandie par MetalFX ; l'écran étire
// ensuite le tampon arrière jusqu'à sa taille native.
void rt_ios_metal_config(char *out, size_t size) {
    double scale;
    rt_ios_metal_keys(out, size, rt_ios_max_fps(), getenv("P2_IOS_UPSCALE"), &scale);
    if (scale < 1) fprintf(stderr, "[ios] MetalFX : rendu à %.0f %% du tampon arrière, agrandi par MetalFX\n", scale * 100);
}
// Réglage d'agrandissement MetalFX sans rendu Metal : sans effet, dit une fois.
static void upscale_ignored(void) {
    double scale;
    char keys[96];
    rt_ios_metal_keys(keys, sizeof(keys), 60, getenv("P2_IOS_UPSCALE"), &scale);
    if (scale < 1) fprintf(stderr, "[ios] MetalFX : agrandissement %g ignoré (rendu OpenGL)\n", scale);
}

int rt_ios_metal_prepare(void) {
    // Metal par défaut ; le réglage ou P2_RENDERER=opengl gardent OpenGL.
    if (rt_renderer_request(getenv("P2_RENDERER")) < 0) { upscale_ignored(); return 0; }
    char why[256];
    if (!d3d9metal_linked()) {
        fprintf(stderr, "[ios] renderer: libd3d9metal not linked in (build without --d3d9metal), staying on OpenGL\n");
        setenv("P2_RENDERER", "opengl", 1);
        upscale_ignored();
        return 0;
    }
    if (!rt_ios_metal_usable(why, sizeof(why))) {
        fprintf(stderr, "[ios] renderer: Metal unusable (%s), staying on OpenGL\n", why);
        setenv("P2_RENDERER", "opengl", 1);   // src/main.c ne tente alors pas libd3d9metal
        upscale_ignored();
        return 0;
    }
    setenv("P2_RENDERER", "d3d9", 1);
    fprintf(stderr, "[ios] renderer: Metal (%s)\n", why);
    const char *home = getenv("HOME");
    if (!getenv("P2_D3D9_CACHE") && home) {
        char cache[1024];
        snprintf(cache, sizeof(cache), "%s/Library/Caches/d3d9metal", home);
        setenv("P2_D3D9_CACHE", cache, 0);   // runtime/d3d9.c crée le dossier
    }
    char ours[256];
    char fps_keys[128];
    rt_ios_metal_config(fps_keys, sizeof(fps_keys));
    // Tighter iOS Metal memory caps than macOS desktop defaults (runtime/d3d9.c) so
    // Host_Changelevel overlaps stay safely below iOS Jetsam limits. User-supplied
    // MTLD3D_CONFIG still comes last and wins.
    snprintf(ours, sizeof(ours),
             "memory.pageboxPoolCapMB=32;memory.vbibRetentionCapMB=96;memory.vramBudgetMB=512;%s",
             fps_keys);
    const char *given = getenv("MTLD3D_CONFIG");
    if (!given || !*given) setenv("MTLD3D_CONFIG", ours, 1);
    else {
        size_t length = strlen(ours) + 1 + strlen(given) + 1;
        char *joined = malloc(length);
        if (joined) {
            snprintf(joined, length, "%s;%s", ours, given);
            setenv("MTLD3D_CONFIG", joined, 1);
            free(joined);
        }
    }
    rt_d3d9_on_present = presented;
    rt_d3d9_before_present = before_present_capture;
    return 1;
}

static __weak CAMetalLayer *g_metal_layer;
static int g_metal_hud_on = -1;
static NSString *const kP2MetalHUDKey = @"P2MetalHUD";

static void apply_metal_hud(CAMetalLayer *layer) {
    if (!layer) return;
    if (g_metal_hud_on < 0) {
        const char *env = getenv("DM_METAL_HUD");
        if (env && *env) g_metal_hud_on = atoi(env) != 0;
        else g_metal_hud_on = [NSUserDefaults.standardUserDefaults boolForKey:kP2MetalHUDKey] ? 1 : 0;
    }
    if ([layer respondsToSelector:@selector(setDeveloperHUDProperties:)]) {
        if (g_metal_hud_on) {
            layer.developerHUDProperties = @{@"mode": @"default"};
        } else {
            layer.developerHUDProperties = @{@"mode": @"disabled"};
        }
    }
}

int p2_metal_hud_available(void) {
    return g_metal_layer != nil && [g_metal_layer respondsToSelector:@selector(setDeveloperHUDProperties:)];
}

int p2_metal_hud_enabled(void) {
    if (g_metal_hud_on < 0) {
        const char *env = getenv("DM_METAL_HUD");
        if (env && *env) g_metal_hud_on = atoi(env) != 0;
        else g_metal_hud_on = [NSUserDefaults.standardUserDefaults boolForKey:kP2MetalHUDKey] ? 1 : 0;
    }
    return g_metal_hud_on != 0;
}

void p2_metal_set_hud_enabled(int enabled) {
    g_metal_hud_on = enabled ? 1 : 0;
    [NSUserDefaults.standardUserDefaults setBool:(g_metal_hud_on != 0) forKey:kP2MetalHUDKey];
    setenv("DM_METAL_HUD", g_metal_hud_on ? "1" : "0", 1);
    dispatch_async(dispatch_get_main_queue(), ^{
        apply_metal_hud(g_metal_layer);
        fprintf(stderr, "[ios] Metal Performance HUD: %s\n", g_metal_hud_on ? "on" : "off");
    });
}

void rt_ios_metal_view_created(void *metal_view) {
    UIView *view = (__bridge UIView *)metal_view;
    // SDL : échelle native de l'écran si la fenêtre est haute résolution, 1 sinon.
    rt_ios_view_set_scale(metal_view, rt_ios_render_scale());
    CAMetalLayer *layer = (CAMetalLayer *)view.layer;
    g_metal_layer = layer;
    apply_metal_hud(layer);
    fprintf(stderr, "[ios] Metal view: %.0fx%.0f points, scale %.2f, drawable %.0fx%.0f\n", view.bounds.size.width,
            view.bounds.size.height, layer.contentsScale, layer.drawableSize.width, layer.drawableSize.height);
    rt_ios_request_frame_rate();
}
#endif
