// État du jeu pour les commandes tactiles : interface du jeu (menus, pause,
// écrans de chargement) affichée ou non.
//
// Aucun appel SDL ne le dit sur iOS : le moteur ne capture jamais la souris et
// appelle SDL_ShowCursor(1) à chaque image, en partie comme au menu. On demande
// donc au moteur : IEngineVGui (« VEngineVGui001 », obtenu par CreateInterface
// d'engine.so), méthode IsGameUIVisible, 4e entrée de sa table virtuelle (deux
// destructeurs, GetPanel, IsGameUIVisible ; vérifié dans le code traduit :
// m_pGameUI ? m_pGameUI->IsGameUIActive() : false).
//
// Il règle aussi, pour la manette virtuelle du stick tactile (touch_controls.m),
// la courbe de réponse du déplacement au joystick (joy_response_move) : voir
// plus bas.
//
// Appelé depuis SDL_PollEvent (sdl_ios.m), sur le thread principal du jeu,
// verrou invité tenu, au plus dix fois par seconde.
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#include <SDL.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include "env_ios.h"
#include "game_ios.h"
#include "modules.h"
#include "p2_savestates.h"
#include "rt.h"

static uint32_t engine_vgui;      // objet IEngineVGui invité (0 : pas encore)
static uint32_t engine_client;    // objet IVEngineClient invité (VEngineClient015 ou 013 ; 0 : pas encore, 1 : absent)
static uint32_t engine_cmd_slot = 108; // VEngineClient015 = 108, VEngineClient013 (L4D2) = 106
static int ui_visible = 1;        // menus au démarrage
static uint64_t next_query, next_lookup;

// General-purpose thread-safe engine command queue & live telemetry (used by Local Multiplayer & quick actions).
static pthread_mutex_t g_cmd_lock = PTHREAD_MUTEX_INITIALIZER;
static char g_cmd_queue[16][512];
static int g_cmd_head, g_cmd_tail, g_cmd_count;
static _Atomic int g_eng_in_game = 0;
static _Atomic int g_eng_connected = 0;
static _Atomic int g_eng_max_clients = 4;
static char g_eng_level[128] = "";

void rt_ios_engine_exec(const char *cmd) {
    if (!cmd || !*cmd) return;
    pthread_mutex_lock(&g_cmd_lock);
    if (g_cmd_count < 16) {
        snprintf(g_cmd_queue[g_cmd_tail], sizeof(g_cmd_queue[g_cmd_tail]), "%s", cmd);
        g_cmd_tail = (g_cmd_tail + 1) % 16;
        g_cmd_count++;
    }
    pthread_mutex_unlock(&g_cmd_lock);
}

static int poll_engine_exec(char *out, size_t cap) {
    int got = 0;
    pthread_mutex_lock(&g_cmd_lock);
    if (g_cmd_count > 0) {
        snprintf(out, cap, "%s", g_cmd_queue[g_cmd_head]);
        g_cmd_head = (g_cmd_head + 1) % 16;
        g_cmd_count--;
        got = 1;
    }
    pthread_mutex_unlock(&g_cmd_lock);
    return got;
}

int rt_ios_engine_in_game(void) { return atomic_load_explicit(&g_eng_in_game, memory_order_relaxed); }
int rt_ios_engine_is_connected(void) { return atomic_load_explicit(&g_eng_connected, memory_order_relaxed); }
int rt_ios_engine_max_clients(void) { return atomic_load_explicit(&g_eng_max_clients, memory_order_relaxed); }
void rt_ios_engine_level(char *out, size_t cap) {
    if (!out || !cap) return;
    pthread_mutex_lock(&g_cmd_lock);
    snprintf(out, cap, "%s", g_eng_level);
    pthread_mutex_unlock(&g_cmd_lock);
}

void rt_input_nudge_mouse(void);   // runtime/sdl_input.c
int rt_ios_game_ui_visible(void) { return ui_visible; }

// ---- Courbe de réponse du déplacement au joystick ------------------------
// La configuration Xbox du jeu (cfg/joy_configuration.cfg, config.cfg) règle
// joy_response_move à 5 : inclinaison réduite de moitié jusqu'à 60 %, entière
// au-delà, d'où un trou entre 30 et 60 % de la vitesse de marche. Mesuré dans
// le simulateur : vitesse = 175 × courbe((axe - 0,15) / 0,85), 0,15 étant
// joy_forwardthreshold/joy_sidethreshold. Pour le stick tactile, le jeu passe
// en réponse linéaire (0) tant que la manette virtuelle est là, et retrouve sa
// valeur quand elle part (vraie manette branchée).
//
// Variables lues et écrites par ICvar (libvstdlib.so ; « VEngineCvar007 »
// pour Portal 2, « VEngineCvar004 » pour HL2) : FindCommandBase, 14e entrée de
// sa table pour Portal 2 (IAppSystem en a 8, puis AllocateDLLIdentifier,
// Register/UnregisterConCommand, UnregisterConCommands, GetCommandLineValue ;
// même indice que l'outil SAR), 11e pour HL2 (game_ios.c). Le résultat
// est vérifié par son nom (ConCommandBase : vptr, m_pNext, m_bRegistered,
// m_pszName) avant tout usage ; la valeur est posée par IConVar::SetValue(const
// char *), 1re entrée de la table d'IConVar (à +24 dans ConVar), et relue dans
// m_pszString (+36) du parent (+28).
static uint32_t icvar;            // 0 : pas encore ; 1 : introuvable
static int linear_wanted;         // demandé par touch_controls.m
static char saved_response[16];   // valeur du jeu à rendre ("" : rien à rendre)
static int response = -1;         // valeur actuelle de joy_response_move (-1 : inconnue)
static int convar_broken;         // vérification échouée : ne plus rien tenter
static _Atomic int instructor_wanted = -1;   // 0 = désactivé par défaut sur iOS, 1 = activé par l'utilisateur
static int instructor_applied = -1;

void rt_ios_move_response_linear(int on) { linear_wanted = on; }
int rt_ios_move_response(void) { return response; }
void rt_ios_set_game_instructor(int on) {
    atomic_store_explicit(&instructor_wanted, on ? 1 : 0, memory_order_relaxed);
}
int rt_ios_game_instructor(void) {
    int v = atomic_load_explicit(&instructor_wanted, memory_order_relaxed);
    if (v < 0) v = rt_ios_env_flag("P2_GAME_INSTRUCTOR", 0);
    return v != 0;
}

static uint32_t guest_text(const char *text) {
    uint32_t address = rt_alloc((uint32_t)strlen(text) + 1);
    if (address) memcpy(GPTR(address), text, strlen(text) + 1);
    return address;
}
static int plausible(uint32_t address) { return address >= 0x10000 && address < RT_IMPORT_BASE - 64; }
// ConVar invitée de ce nom, ou 0.
static uint32_t find_convar(CPU *c, const char *name) {
    if (!icvar) {
        const GuestModule *vstdlib = rt_find_module("libvstdlib.so");
        uint32_t create = vstdlib ? rt_module_symbol(vstdlib, "CreateInterface") : 0;
        uint32_t text = create ? guest_text(rt_ios_current_game()->cvar_interface) : 0;
        uint32_t args[2] = {text, 0};
        icvar = text ? rt_invoke(c, create, args, 2) : 0;
        rt_free(text);
        if (!icvar) icvar = 1;
    }
    if (icvar == 1) return 0;
    uint32_t text = guest_text(name);
    if (!text) return 0;
    uint32_t args[2] = {icvar, text};
    uint32_t base = rt_invoke(c, R32(R32(icvar) + rt_ios_current_game()->find_command_base * 4), args, 2);
    rt_free(text);
    if (!plausible(base) || !plausible(R32(base + 12)) || strcmp(GPTR(R32(base + 12)), name) ||
        !plausible(R32(base + 28))) return 0;
    return base;
}
static const char *convar_string(uint32_t convar) {
    uint32_t text = R32(R32(convar + 28) + 36);
    return plausible(text) ? GPTR(text) : "";
}
static int set_convar(CPU *c, uint32_t convar, const char *value) {
    uint32_t text = guest_text(value);
    if (!text) return 0;
    uint32_t args[2] = {convar + 24, text};
    rt_invoke(c, R32(R32(convar + 24)), args, 2);
    rt_free(text);
    return !strcmp(convar_string(convar), value);
}
static void update_move_response(CPU *c) {
    if (convar_broken) return;
    uint32_t convar = find_convar(c, "joy_response_move");
    if (!convar) {
        if (icvar && !ui_visible) { convar_broken = 1; fprintf(stderr, "[ios] joy_response_move introuvable : réponse du jeu gardée\n"); }
        return;
    }
    const char *now = convar_string(convar);
    if (linear_wanted && strcmp(now, "0")) {
        // Pas pendant un menu : la configuration y est encore exécutée et
        // écraserait la valeur ; elle l'est avant l'entrée en partie.
        if (ui_visible) { response = now[0] ? (int)strtol(now, NULL, 10) : -1; return; }
        snprintf(saved_response, sizeof(saved_response), "%s", now);
        if (!set_convar(c, convar, "0")) {
            convar_broken = 1; saved_response[0] = 0;
            fprintf(stderr, "[ios] joy_response_move : écriture non vérifiée, réponse du jeu gardée\n");
        } else fprintf(stderr, "[ios] joy_response_move %s -> 0 (stick tactile linéaire)\n", saved_response);
    } else if (!linear_wanted && saved_response[0]) {
        if (!strcmp(now, "0")) set_convar(c, convar, saved_response);
        fprintf(stderr, "[ios] joy_response_move rendu : %s\n", convar_string(convar));
        saved_response[0] = 0;
    }
    now = convar_string(convar);
    response = now[0] ? (int)strtol(now, NULL, 10) : -1;
}

// On iOS touch controls, Portal 2's Game Instructor constantly pops up PC
// keyboard/mouse prompts (compounded by the offline Steam stub leaving
// game_instructor_counts.txt empty so hints repeat). Default both cvars off
// unless the user enables "Tutorial Hints" in Aperture OS settings or sets
// P2_GAME_INSTRUCTOR=1.
static void update_game_instructor(CPU *c) {
    if (convar_broken || ui_visible) return;
    int wanted = rt_ios_game_instructor() ? 1 : 0;
    const char *target = wanted ? "1" : "0";
    int changed = 0;
    static const char *const cvars[] = {"gameinstructor_enable", "cl_showhelp"};
    for (size_t i = 0; i < sizeof(cvars) / sizeof(*cvars); ++i) {
        uint32_t cv = find_convar(c, cvars[i]);
        if (!cv) continue;
        const char *cur = convar_string(cv);
        if (strcmp(cur, target)) {
            char prev[32];
            snprintf(prev, sizeof(prev), "%s", cur[0] ? cur : "?");
            if (set_convar(c, cv, target)) {
                fprintf(stderr, "[ios] %s %s -> %s\n", cvars[i], prev, target);
                changed = 1;
            }
        }
    }
    if (changed || instructor_applied != wanted) instructor_applied = wanted;
}

// ---- Commandes console (P2_IOS_AUTOEXEC, ci-dessous) ----------------------
// Trouvées par ICvar (FindCommandBase, comme les variables), puis leur rappel
// appelé directement avec un CCommand invité : ConCommand garde le rappel à
// +24 et ses drapeaux à +32 (bit 1 : rappel à arguments, bit 2 : interface) ;
// CCommand = argc, taille d'argv[0], deux tampons de 512 octets, 64 pointeurs.
// Diagnostics seulement (getpos ; P2_IOS_AUTOEXEC pour le banc). Une commande
// du serveur (setpos…) passe par « cmd », qui l'envoie comme un joueur.
static void run_console_command(CPU *c, const char *line) {
    enum { ARGV = 64, LENGTH = 512, SIZE = 8 + 2 * LENGTH + 4 * ARGV };
    char name[64] = {0};
    sscanf(line, "%63s", name);
    if (!name[0] || strlen(line) >= LENGTH) return;
    if (!icvar) find_convar(c, "joy_response_move");   // initialise icvar
    if (icvar <= 1) return;
    uint32_t text = guest_text(name);
    if (!text) return;
    uint32_t args[2] = {icvar, text};
    uint32_t base = rt_invoke(c, R32(R32(icvar) + rt_ios_current_game()->find_command_base * 4), args, 2);
    rt_free(text);
    if (!plausible(base) || !plausible(R32(base + 12)) || strcmp(GPTR(R32(base + 12)), name)) {
        fprintf(stderr, "[ios] commande %s introuvable\n", name); return;
    }
    uint32_t callback = R32(base + 24); uint8_t bits = *(uint8_t *)GPTR(base + 32);
    if (!plausible(callback) || (bits & 4)) { fprintf(stderr, "[ios] commande %s : rappel inattendu\n", name); return; }
    uint32_t command = rt_alloc(SIZE);
    if (!command) return;
    memset(GPTR(command), 0, SIZE);
    char *full = GPTR(command + 8), *argv = GPTR(command + 8 + LENGTH);
    snprintf(full, LENGTH, "%s", line);
    // Mots séparés par des espaces, chacun terminé par un zéro dans m_pArgvBuffer.
    uint32_t argc = 0, at = 0;
    for (const char *p = line; *p && argc < ARGV;) {
        while (*p == ' ') ++p;
        if (!*p) break;
        W32(command + 8 + 2 * LENGTH + 4 * argc, command + 8 + LENGTH + at);
        while (*p && *p != ' ' && at < LENGTH - 1) argv[at++] = *p++;
        argv[at++] = 0; ++argc;
    }
    W32(command, argc); W32(command + 4, (uint32_t)strlen(name));
    fprintf(stderr, "[ios] commande %s\n", line);
    if (bits & 2) rt_invoke(c, callback, &command, 1); else rt_invoke(c, callback, NULL, 0);
    rt_free(command);
}
// P2_IOS_AUTOEXEC="var=valeur;commande args;pause 2;…" : exécuté 5 s après la
// première entrée en partie (banc : sv_cheats=1;cmd setpos …;cmd setang …) ;
// « pause N » attend N secondes avant la suite.
static void autoexec(CPU *c) {
    static int done; static uint64_t resume; static char plan[1024]; static char *next, *save;
    if (done || ui_visible) return;
    uint64_t now = SDL_GetTicks64();
    if (!next) {
        const char *e = getenv("P2_IOS_AUTOEXEC");
        if (!e || !*e) { done = 1; return; }
        snprintf(plan, sizeof(plan), "%s", e);
        next = strtok_r(plan, ";", &save);
        resume = now + 5000;
    }
    while (next && now >= resume) {
        char *item = next; next = strtok_r(NULL, ";", &save);
        while (*item == ' ') ++item;
        char *equal = strchr(item, '=');
        double seconds;
        if (sscanf(item, "pause %lf", &seconds) == 1) resume = now + (uint64_t)(seconds * 1000);
        else if (equal && !strchr(item, ' ')) {
            *equal = 0;
            uint32_t convar = find_convar(c, item);
            int ok = convar && set_convar(c, convar, equal + 1);
            fprintf(stderr, "[ios] %s = %s : %s\n", item, equal + 1, ok ? "posé" : "échec");
        } else run_console_command(c, item);
    }
    if (!next) done = 1;
}

static void ensure_engine_client(CPU *c) {
    if (engine_client) return;
    const GuestModule *engine = rt_find_module("engine.so");
    uint32_t create = engine ? rt_module_symbol(engine, "CreateInterface") : 0;
    if (!create) return;
    const int is_l4d2 = !strcmp(rt_ios_current_game()->name, "l4d2");
    const char *iface = is_l4d2 ? "VEngineClient013" : "VEngineClient015";
    engine_cmd_slot = is_l4d2 ? 106u : 108u;
    uint32_t name = guest_text(iface);
    if (!name) return;
    uint32_t args[2] = {name, 0};
    engine_client = rt_invoke(c, create, args, 2);
    rt_free(name);
    if (engine_client) {
        fprintf(stderr, "[ios] IVEngineClient (%s, cmd slot %u) à %#x\n", iface, engine_cmd_slot, engine_client);
    } else {
        engine_client = 1; // absent (ex. HL2 / Portal 1)
    }
}

static void exec_unrestricted_cmd(CPU *c, const char *cmd) {
    ensure_engine_client(c);
    if (engine_client > 1 && plausible(R32(engine_client))) {
        uint32_t text = guest_text(cmd);
        if (text) {
            uint32_t method = R32(R32(engine_client) + engine_cmd_slot * 4);
            uint32_t args[2] = {engine_client, text};
            fprintf(stderr, "[ios] ClientCmd_Unrestricted: %s\n", cmd);
            rt_invoke(c, method, args, 2);
            rt_free(text);
        }
    } else {
        run_console_command(c, cmd);
    }
}

static void dispatch_savestate_commands(CPU *c) {
    char cmd[512];
    while (p2_ss_poll_pending_command(cmd, (int)sizeof(cmd))) {
        exec_unrestricted_cmd(c, cmd);
    }
    while (poll_engine_exec(cmd, sizeof(cmd))) {
        exec_unrestricted_cmd(c, cmd);
    }
}

static void update_savestate_engine_state(CPU *c) {
    ensure_engine_client(c);
    if (engine_client > 1 && plausible(R32(engine_client))) {
        // VEngineClient013 & 015 share: slot 21 = GetMaxClients(), slot 26 = IsInGame(),
        // slot 27 = IsConnected(), slot 53 = GetLevelNameShort()
        uint32_t m_in_game = R32(R32(engine_client) + 26 * 4);
        int in_game = (rt_invoke(c, m_in_game, &engine_client, 1) & 0xff) != 0;
        uint32_t m_conn = R32(R32(engine_client) + 27 * 4);
        int connected = (rt_invoke(c, m_conn, &engine_client, 1) & 0xff) != 0;
        uint32_t m_maxc = R32(R32(engine_client) + 21 * 4);
        int maxc = (int)rt_invoke(c, m_maxc, &engine_client, 1);
        const char *lvl = "";
        if (in_game) {
            uint32_t m_level = R32(R32(engine_client) + 53 * 4);
            uint32_t ptr = rt_invoke(c, m_level, &engine_client, 1);
            if (plausible(ptr)) lvl = GPTR(ptr);
        }
        atomic_store_explicit(&g_eng_in_game, in_game, memory_order_relaxed);
        atomic_store_explicit(&g_eng_connected, connected, memory_order_relaxed);
        if (maxc > 0 && maxc <= 32) atomic_store_explicit(&g_eng_max_clients, maxc, memory_order_relaxed);
        pthread_mutex_lock(&g_cmd_lock);
        snprintf(g_eng_level, sizeof(g_eng_level), "%s", lvl ? lvl : "");
        pthread_mutex_unlock(&g_cmd_lock);
        p2_ss_set_engine_state(in_game, lvl);
    } else {
        atomic_store_explicit(&g_eng_in_game, !ui_visible, memory_order_relaxed);
        p2_ss_set_engine_state(!ui_visible, "");
    }
}

// Left 4 Dead 2's 360controller.cfg begins with `unbindall` ("Prevent mouse/keyboard
// control when gamepad is in use"), which executes automatically the first frame a
// virtual or Bluetooth SDL controller is active in-game (in_joystick.cpp). That wipes
// out every touch-mapped keyboard/mouse binding (+use on 'e', +attack on MOUSE1,
// +attack2 on MOUSE2, +jump on SPACE, +reload on 'r', +duck on CTRL, slots 1-5,
// flashlight on 'f', pause on ESCAPE) while leaving only the left analog walk stick
// working. Re-apply the keyboard/mouse bindings non-destructively (without unbindall,
// so physical Bluetooth controller bindings stay intact too) whenever 360controller.cfg
// loads or the player enters gameplay.
static void ensure_l4d2_touch_binds(CPU *c, uint64_t now) {
    if (strcmp(rt_ios_current_game()->name, "l4d2") != 0) return;
    ensure_engine_client(c);
    if (engine_client <= 1) return;

    static int binds_applied = 0;
    static int last_cfg_loaded = -1;
    static int was_in_game = 0;
    static uint64_t rebind_again_at = 0;

    int cfg_loaded = -1;
    uint32_t cv = find_convar(c, "joy_xcontroller_cfg_loaded");
    if (cv) {
        const char *s = convar_string(cv);
        if (s && *s) cfg_loaded = (int)strtol(s, NULL, 10);
    }

    int in_game = atomic_load_explicit(&g_eng_in_game, memory_order_relaxed) && !ui_visible;
    int need = 0;
    if (!binds_applied) {
        need = 1;
    } else if (cfg_loaded >= 0 && cfg_loaded != last_cfg_loaded) {
        need = 1;
        // Schedule a follow-up pass 600 ms later in case `exec 360controller.cfg` is still
        // pending in Source's command buffer on this tick.
        rebind_again_at = now + 600;
    } else if (in_game && !was_in_game) {
        need = 1;
        rebind_again_at = now + 600;
    } else if (rebind_again_at && now >= rebind_again_at) {
        need = 1;
        rebind_again_at = 0;
    }

    if (cfg_loaded >= 0) last_cfg_loaded = cfg_loaded;
    was_in_game = in_game;
    if (!need) return;

    binds_applied = 1;
    fprintf(stderr, "[ios] L4D2: restoring touch/keyboard/mouse binds (cfg_loaded=%d in_game=%d linear=%d)\n",
            cfg_loaded, in_game, linear_wanted);
    exec_unrestricted_cmd(c,
        "bind \"ESCAPE\" \"cancelselect\"; "
        "bind \"SPACE\" \"+jump\"; "
        "bind \"e\" \"+use\"; "
        "bind \"r\" \"+reload\"; "
        "bind \"CTRL\" \"+duck\"; "
        "bind \"f\" \"impulse 100\"; "
        "bind \"MOUSE1\" \"+attack\"; "
        "bind \"MOUSE2\" \"+attack2\"; "
        "bind \"MOUSE3\" \"+zoom\"");
    exec_unrestricted_cmd(c,
        "bind \"1\" \"slot1\"; "
        "bind \"2\" \"slot2\"; "
        "bind \"3\" \"slot3\"; "
        "bind \"4\" \"slot4\"; "
        "bind \"5\" \"slot5\"; "
        "bind \"w\" \"+forward\"; "
        "bind \"a\" \"+moveleft\"; "
        "bind \"s\" \"+back\"; "
        "bind \"d\" \"+moveright\"; "
        "bind \"q\" \"lastinv\"; "
        "bind \"TAB\" \"+showscores\"");
    if (linear_wanted) {
        exec_unrestricted_cmd(c,
            "joystick 1; joy_advanced 1; joy_advaxisx 3; joy_advaxisy 1; "
            "joy_forwardsensitivity -1.0; joy_sidesensitivity 1.0; "
            "joy_forwardthreshold 0.1; joy_sidethreshold 0.1; "
            "joy_response_move 0; joyadvancedupdate");
    }
}

void rt_ios_game_state_poll(void) {
    CPU *c = rt_foreign_thread_attach();   // thread invité courant : son CPU
    if (!c) return;
    // Dispatch queued Save State commands immediately on the next polled frame.
    dispatch_savestate_commands(c);

    uint64_t now = SDL_GetTicks64();
    if (now < next_query) return;
    next_query = now + 100;
    if (!engine_vgui) {
        if (now < next_lookup) return;
        next_lookup = now + 1000;   // engine.so pas encore initialisé : réessayer
        const GuestModule *engine = rt_find_module("engine.so");
        uint32_t create = engine ? rt_module_symbol(engine, "CreateInterface") : 0;
        static uint32_t name;
        if (!name && (name = rt_alloc(sizeof("VEngineVGui001")))) memcpy(GPTR(name), "VEngineVGui001", sizeof("VEngineVGui001"));
        if (!create || !name) return;
        uint32_t args[2] = {name, 0};
        engine_vgui = rt_invoke(c, create, args, 2);
        if (engine_vgui) fprintf(stderr, "[ios] état du jeu : IEngineVGui à %#x\n", engine_vgui);
        if (!engine_vgui) return;
    }
    uint32_t method = R32(R32(engine_vgui) + 3 * 4);
    int visible = (rt_invoke(c, method, &engine_vgui, 1) & 0xff) != 0;
    if (visible != ui_visible) fprintf(stderr, "[ios] interface du jeu %s\n", visible ? "affichée" : "masquée");
    // En jeu, les commandes tactiles sont une manette : Source ouvre alors ses
    // menus en mode manette, curseur caché et souris ignorée. Un vrai
    // déplacement de souris le ramène en mode souris (runtime/sdl_input.c).
    if (visible && !ui_visible) rt_input_nudge_mouse();
    ui_visible = visible;
    update_savestate_engine_state(c);
    ensure_l4d2_touch_binds(c, now);
    if (linear_wanted || saved_response[0]) update_move_response(c);
    update_game_instructor(c);
    autoexec(c);
}
#endif
