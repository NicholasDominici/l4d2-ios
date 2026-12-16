// SDL sur iOS : tailles en pixels pour le jeu (voir sdl_ios.h).
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#include <SDL.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "lifecycle_ios.h"
#include "scene_ios.h"
#include "settings.h"

// Échelle points -> pixels. Sur simulateur (rendu OpenGL ES logiciel,
// 0,5 image/s en 2622×1206), 1 par défaut. Sur appareil, 2 par défaut (voir
// plus bas), l'échelle native de l'écran étant 3. P2_IOS_RENDER_SCALE=1, =native
// ou une valeur entre les deux (1,5…) : moins de pixels, agrandis par l'écran
// (la vue GL prend cette échelle : rt_ios_gl_create_context, gl_ios.m).
// Sur le thread principal, directement ; sinon en attendant qu'il ait fini.
static void on_main(dispatch_block_t block) {
    if ([NSThread isMainThread]) block();
    else dispatch_sync(dispatch_get_main_queue(), block);
}
float rt_ios_render_scale(void) {
    static float scale;
    if (scale > 0) return scale;
    const char *e = getenv("P2_IOS_RENDER_SCALE");
    int native_requested = e && !strcmp(e, "native");
    float requested = e && *e && !native_requested ? (float)atof(e) : 0;
    if (e && *e && !native_requested && requested <= 1.0f) return scale = 1.0f;
#if TARGET_OS_SIMULATOR
    // Software OpenGL ES on Simulator is slow at 2x, so default to 1x ONLY when
    // Metal (d3d9) is not active. With hardware Metal (libd3d9metal.a), render at
    // crisp 2x Retina just like physical iOS hardware.
    const char *renderer = getenv("P2_RENDERER");
    int using_metal = renderer && !strcmp(renderer, "d3d9");
    if (!using_metal && !native_requested && requested <= 1.0f) return scale = 1.0f;
#endif
    __block CGFloat native = 1;
    on_main(^{ native = UIScreen.mainScreen.nativeScale; });
    if (native <= 1) return scale = 1.0f;
    // Par défaut 2 (iPhone 15 Pro Max : 1864×860 au lieu de 2796×1290) : sans
    // plafond d'écran, 154 i/s contre 90 en natif dans sp_a2_laser_stairs ; le
    // GPU limite (mesuré par tools/ios_bench.py).
    if (!requested && !native_requested) requested = 2.0f;
    return scale = requested > 1.0f && requested < native ? requested : (float)native;
}
static int up(int v) { return (int)lroundf((float)v * rt_ios_render_scale()); }
// Taille de rendu en paysage : écran en points × échelle (résolution du jeu, ios/main_ios.c).
void rt_ios_render_size(int *w, int *h) {
    __block CGSize size = CGSizeZero;
    on_main(^{ size = UIScreen.mainScreen.bounds.size; });
    *w = up((int)fmax(size.width, size.height));
    *h = up((int)fmin(size.width, size.height));
}
static int down(int v) { return (int)lroundf((float)v / rt_ios_render_scale()); }
// Le moteur tourne en plein écran à la taille du mode d'affichage de bureau que SDL lui a donné au
// lancement (il ne reprend pas les changements de taille de la fenêtre). Quand la fenêtre n'a plus
// cette taille (moitié haute du portrait sur le Duo, écran déplié après un lancement replié), les
// positions de souris doivent être ramenées à ce que le moteur croit : sans cela, les touchers
// tombaient à côté des boutons des menus. 1 quand la fenêtre a la taille du mode.
static SDL_Window *game_window;   // pour rt_ios_scene_resync
static void engine_ratio(double *rx, double *ry) {
    *rx = *ry = 1;
    SDL_DisplayMode mode;
    int w = 0, h = 0;
    if (!game_window || SDL_GetDesktopDisplayMode(0, &mode) || mode.w <= 0 || mode.h <= 0) return;
    SDL_GetWindowSize(game_window, &w, &h);
    if (w > 0 && h > 0) { *rx = (double)mode.w / w; *ry = (double)mode.h / h; }
}
static int up_by(int v, double ratio) { return (int)lround(v * (double)rt_ios_render_scale() * ratio); }
static int down_by(int v, double ratio) { return (int)lround(v / (double)rt_ios_render_scale() / ratio); }
void rt_ios_view_set_scale(void *uiview, float wanted) {
    UIView *view = (__bridge UIView *)uiview;
    if (!view || fabs(view.contentScaleFactor - wanted) <= 0.01) return;
    view.contentScaleFactor = wanted;   // contentsScale de la couche (et drawableSize par SDL)
    [view setNeedsLayout];
    [view layoutIfNeeded];
}

void rt_ios_touch_controls_attach(SDL_Window *window);
void rt_ios_game_state_poll(void);
SDL_Window *rt_ios_create_window(const char *title, int x, int y, int w, int h, Uint32 flags) {
    if (rt_ios_render_scale() > 1) flags |= SDL_WINDOW_ALLOW_HIGHDPI;
    rt_ios_lifecycle_init();   // pause en arrière-plan (lifecycle_ios.m)
    // SDK 27 : la fenêtre doit appartenir à la scène (scene_ios.m), sinon elle
    // reste détachée (noire) et en portrait. SDL 2.30 crée l'UIWindow sans scène :
    // on attend la scène avant, et on l'y rattache dès la création.
    rt_ios_scene_wait(5);
    rt_ios_scene_ignore_screen_changes();   // plier le Duo débranche un écran : SDL plantait
    SDL_Window *window = SDL_CreateWindow(title, x, y, down(w), down(h), flags);
    rt_ios_scene_adopt(window);
    game_window = window;
    rt_ios_touch_controls_attach(window);   // commandes tactiles (touch_controls.m)
    return window;
}
void rt_ios_get_window_size(SDL_Window *window, int *w, int *h) {
    int pw = 0, ph = 0;
    SDL_GetWindowSize(window, &pw, &ph);
    if (w) *w = up(pw);
    if (h) *h = up(ph);
}
void rt_ios_set_window_size(SDL_Window *window, int w, int h) { SDL_SetWindowSize(window, down(w), down(h)); }
static void mode_up(SDL_DisplayMode *mode) { mode->w = up(mode->w); mode->h = up(mode->h); }
int rt_ios_set_window_display_mode(SDL_Window *window, const SDL_DisplayMode *mode) {
    if (!mode) return SDL_SetWindowDisplayMode(window, NULL);
    SDL_DisplayMode m = *mode; m.w = down(m.w); m.h = down(m.h);
    return SDL_SetWindowDisplayMode(window, &m);
}
int rt_ios_get_window_display_mode(SDL_Window *window, SDL_DisplayMode *mode) {
    int r = SDL_GetWindowDisplayMode(window, mode); if (!r && mode) mode_up(mode); return r;
}
int rt_ios_get_current_display_mode(int display, SDL_DisplayMode *mode) {
    int r = SDL_GetCurrentDisplayMode(display, mode); if (!r && mode) mode_up(mode); return r;
}
int rt_ios_get_desktop_display_mode(int display, SDL_DisplayMode *mode) {
    int r = SDL_GetDesktopDisplayMode(display, mode); if (!r && mode) mode_up(mode); return r;
}
int rt_ios_get_display_bounds(int display, SDL_Rect *rect) {
    int r = SDL_GetDisplayBounds(display, rect);
    if (!r && rect) { rect->x = up(rect->x); rect->y = up(rect->y); rect->w = up(rect->w); rect->h = up(rect->h); }
    return r;
}
Uint32 rt_ios_get_mouse_state(int *x, int *y) {
    int px = 0, py = 0;
    Uint32 buttons = SDL_GetMouseState(&px, &py);
    double rx, ry;
    engine_ratio(&rx, &ry);
    if (x) *x = up_by(px, rx);
    if (y) *y = up_by(py, ry);
    return buttons;
}
void rt_ios_warp_mouse_in_window(SDL_Window *window, int x, int y) {
    double rx, ry;
    engine_ratio(&rx, &ry);
    SDL_WarpMouseInWindow(window, down_by(x, rx), down_by(y, ry));
}

// Positions absolues et tailles de fenêtre en pixels ; les déplacements
// relatifs (visée) gardent leur échelle, pour ne pas tripler la sensibilité.
int rt_ios_poll_event(SDL_Event *event) {
    rt_ios_pause_while_inactive();   // app quittée : attendre son retour (lifecycle_ios.m)
    rt_ios_scene_resync(game_window);   // taille de la fenêtre SDL = celle de sa vue (scene_ios.m)
    rt_ios_game_state_poll();   // menus/chargement ou partie (game_state.c), pour les commandes tactiles
    int got = SDL_PollEvent(event);
    if (!got || !event) return got;
    double rx, ry;
    engine_ratio(&rx, &ry);
    if (rt_ios_render_scale() <= 1 && rx == 1 && ry == 1) return got;
    switch (event->type) {
    case SDL_MOUSEMOTION: event->motion.x = up_by(event->motion.x, rx); event->motion.y = up_by(event->motion.y, ry); break;
    case SDL_MOUSEBUTTONDOWN: case SDL_MOUSEBUTTONUP:
        event->button.x = up_by(event->button.x, rx); event->button.y = up_by(event->button.y, ry); break;
    case SDL_WINDOWEVENT:
        if (event->window.event == SDL_WINDOWEVENT_RESIZED || event->window.event == SDL_WINDOWEVENT_SIZE_CHANGED) {
            event->window.data1 = up(event->window.data1); event->window.data2 = up(event->window.data2);
        }
        break;
    default: break;
    }
    return got;
}
#endif
