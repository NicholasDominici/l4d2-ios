// Remplacements natifs de fonctions invitées chaudes (tools/lift.py,
// NATIVE_OVERRIDES). La fonction traduite reste disponible : P2_NATIVE_<NOM>=0
// la rétablit (comparaison A/B, repli si un remplacement pose problème).
#include "rt.h"
#include "posix.h"
#include "modules.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

int rt_native_enabled(const char *name, int *state) {
    int value = __atomic_load_n(state, __ATOMIC_RELAXED);
    if (value < 0) {
        char variable[64];
        snprintf(variable, sizeof(variable), "P2_NATIVE_%s", name);
        const char *e = getenv(variable);
        value = !(e && !strcmp(e, "0"));
        // Volume Mac sensible à la casse : le correcteur invité reste utile.
        if (value && !strcmp(name, "PATHMATCH") && !rt_paths_case_insensitive()) value = 0;
        __atomic_store_n(state, value, __ATOMIC_RELAXED);
    }
    return value;
}

// pathmatch(const char *in, char **out, bool allow_basename_mismatch,
//           char *buffer, size_t size) de filesystem_stdio (Valve, Linux).
// L'original met *out à NULL, et si access(in) réussit rend false sans rien
// changer ; sinon il cherche une variante de casse dossier par dossier.
// L'appelant utilise alors *out à la place de in. Ici, aucune variante n'est
// cherchée : utilisé seulement quand toutes les racines résolvent la casse
// (APFS insensible sur Mac, paths.c et case_path.c sur iOS). Résultat : *out
// reste NULL, retour false, comme l'original quand le chemin existe tel quel.
int rt_native_pathmatch(CPU *c, uint32_t entry) {
    (void)entry;
    uint32_t out = R32(c->esp + 8);
    if (out) W32(out, 0);
    c->eax = 0;
    rt_return(c);
    return 1;
}

// CBaseFileSystem::OpenForWrite(this, name, mode, pathID). VVIS/VRAD
// lowercase absolute map names, but the Linux filesystem checks mounted
// prefixes case-sensitively before fopen. Canonicalize only the game root on
// case-insensitive volumes, then execute the original function and its checks.
int rt_native_open_for_write(CPU *c, uint32_t entry) {
    static _Thread_local int active;
    if (active) return 0;
    uint32_t args[4];
    for (unsigned i = 0; i < 4; ++i) args[i] = R32(c->esp + 4 + 4*i);
    rt_string_length(c, args[1]);
    const char *path = GPTR(args[1]); char canonical[PATH_MAX];
    if (path[0] != '/' || !rt_canonical_game_path(path, canonical) || !strcmp(path, canonical)) return 0;
    uint32_t rewritten = rt_alloc((uint32_t)strlen(canonical) + 1);
    if (!rewritten) return 0;
    strcpy(GPTR(rewritten), canonical); args[1] = rewritten;
    active = 1;
    c->eax = rt_invoke(c, entry, args, 4);
    active = 0;
    rt_free(rewritten);
    rt_return(c);
    return 1;
}

// CVEngineServer::GetChangeAccessor(this, const edict_t *) d'engine.so :
//     sub esp,0x18 ; push [esp+0x20] (l'edict) ; call NUM_FOR_EDICT
//     mov edx,[sv.edictchangeinfo] ; add esp,0x1c ; lea eax,[edx+eax*4] ; ret
// avec NUM_FOR_EDICT : mov eax,[esp+4] ; sub eax,[sv.edicts] ; sar eax,4 ; ret.
// Quand on quitte en pleine partie, le moteur remet sv.edicts à zéro avant que
// les entités aient fini d'appeler NetworkStateChanged. L'index devient alors
// l'adresse de l'edict divisée par 16. Sous Linux le tas est sous 2 Go : le
// pointeur obtenu retombe dans de la mémoire projetée, sans effet visible. Ici
// le tas invité est au-dessus de 0x80000000 (heap.c) : le décalage arithmétique
// rend l'index négatif et l'accès tombe hors de toute projection (SIGBUS).
// Même calcul que l'original tant que sv.edicts est valide ; sinon, un
// accesseur factice que l'appelant peut lire et écrire sans conséquence.
// Les adresses des deux tableaux sont lues dans le code invité : tools/lift.py
// a vérifié les octets de GetChangeAccessor, ceux de NUM_FOR_EDICT le sont ici
// (sinon 0 : la fonction traduite s'exécute).
static struct { uint32_t entry, edicts_at, infos_at, scratch; int valid; } accessor;

// Native host-fiber implementation of Valve's vstdlib Coroutine_* API (used by
// L4D2's gcsdk/job.cpp). Valve's Linux implementation switches stacks by saving
// ESP slices and calling longjmp downward to a stack below the caller, which
// cannot unwind/resume host ARM64 frames in AOT-recompiled code. Each coroutine
// instead runs on its own host pthread with a guarded guest stack and strict
// lockstep mutex/condvar handoff so caller and coroutine never execute guest
// code concurrently and share the caller's guest TLS (tid / gs_base).
enum { CORO_CREATED = 0, CORO_RUNNING = 1, CORO_YIELDED = 2, CORO_DONE = 3, CORO_CANCELLED = 4 };
typedef struct HostCoro {
    int32_t id;
    uint32_t func, param;
    uint32_t stack, stack_len, stack_high;
    CPU cpu;
    pthread_t thread;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    int started, state, cancel_pending, linked;
    struct HostCoro *next;
} HostCoro;

static HostCoro *coro_list;
static int32_t next_coro_id = 1;
static _Thread_local HostCoro *tls_active_coro;

static HostCoro *coro_find(int32_t id) {
    if (id <= 0) return NULL;
    for (HostCoro *co = coro_list; co; co = co->next)
        if (co->id == id) return co;
    return NULL;
}

static void coro_unlink(HostCoro *target) {
    if (!target->linked) return;
    HostCoro **link = &coro_list;
    while (*link && *link != target) link = &(*link)->next;
    if (*link) *link = target->next;
    target->next = NULL;
    target->linked = 0;
}

static void coro_reap(HostCoro *co, int unmap_guest) {
    coro_unlink(co);
    if (co->started) {
        pthread_mutex_lock(&co->lock);
        if (co->state != CORO_DONE) {
            co->state = CORO_CANCELLED;
            pthread_cond_signal(&co->cond);
        }
        pthread_mutex_unlock(&co->lock);
        unsigned saved = rt_guest_suspend();
        pthread_join(co->thread, NULL);
        rt_guest_resume(saved);
        co->started = 0;
        if (unmap_guest && co->stack) {
            rt_munmap(co->stack, co->stack_len);
            co->stack = 0;
        }
    }
    pthread_cond_destroy(&co->cond);
    pthread_mutex_destroy(&co->lock);
    free(co);
}

static int coro_map_stack(CPU *c, HostCoro *co, uint32_t size) {
    uint32_t page = (uint32_t)rt_host_page_size();
    size = (size + 4095u) & ~4095u;
    co->stack_len = ((page + size + page - 1u) & ~(page - 1u)) + page;
    co->stack = rt_mmap(c, 0, co->stack_len, 3, 0x22, -1, 0);
    if (co->stack == UINT32_MAX) { co->stack = 0; return -1; }
    if (rt_mprotect(co->stack, page, 0) ||
        rt_mprotect(co->stack + page + size, co->stack_len - page - size, 0))
        rt_trap(c, c->eip, "coroutine guest stack protection failed");
    co->stack_high = co->stack + page + size;
    co->cpu.esp = co->stack_high;
    return 0;
}

static void *coro_thread_entry(void *opaque) {
    HostCoro *co = opaque;
    tls_active_coro = co;
    pthread_mutex_lock(&co->lock);
    while (co->state == CORO_CREATED) pthread_cond_wait(&co->cond, &co->lock);
    int state = co->state;
    pthread_mutex_unlock(&co->lock);
    if (state == CORO_CANCELLED) {
        tls_active_coro = NULL;
        return NULL;
    }
    rt_guest_enter();
    rt_invoke(&co->cpu, co->func, &co->param, 1);
    rt_guest_leave();
    pthread_mutex_lock(&co->lock);
    co->state = CORO_DONE;
    pthread_cond_signal(&co->cond);
    pthread_mutex_unlock(&co->lock);
    tls_active_coro = NULL;
    return NULL;
}

static void coro_destroy_all(void) {
    while (coro_list) {
        HostCoro *co = coro_list;
        coro_list = co->next;
        co->next = NULL;
        co->linked = 0;
        if (co->started) {
            pthread_mutex_lock(&co->lock);
            if (co->state != CORO_DONE) {
                co->state = CORO_CANCELLED;
                pthread_cond_signal(&co->cond);
            }
            pthread_mutex_unlock(&co->lock);
            pthread_join(co->thread, NULL);
            co->started = 0;
        }
        pthread_cond_destroy(&co->cond);
        pthread_mutex_destroy(&co->lock);
        free(co);
    }
    next_coro_id = 1;
    tls_active_coro = NULL;
}

int rt_native_coroutine_create(CPU *c, uint32_t entry) {
    (void)entry;
    HostCoro *co = calloc(1, sizeof(*co));
    if (!co) rt_trap(c, c->eip, "Coroutine_Create out of memory");
    if (next_coro_id <= 0) next_coro_id = 1;
    co->id = next_coro_id++;
    co->func = R32(c->esp + 4);
    co->param = R32(c->esp + 8);
    co->state = CORO_CREATED;
    pthread_mutex_init(&co->lock, NULL);
    pthread_cond_init(&co->cond, NULL);
    co->next = coro_list;
    coro_list = co;
    co->linked = 1;
    c->eax = (uint32_t)co->id;
    rt_return(c);
    return 1;
}

int rt_native_coroutine_continue(CPU *c, uint32_t entry) {
    (void)entry;
    int32_t id = (int32_t)R32(c->esp + 4);
    HostCoro *co = coro_find(id);
    if (!co || co->state == CORO_DONE || co->state == CORO_CANCELLED || co->state == CORO_RUNNING) {
        c->eax = 0;
        rt_return(c);
        return 1;
    }
    rt_thread_pointer(c);
    if (!co->started) {
        rt_cpu_reset(&co->cpu);
        if (coro_map_stack(c, co, 256u * 1024u)) {
            coro_reap(co, 1);
            c->eax = 0;
            rt_return(c);
            return 1;
        }
        pthread_attr_t attr;
        int err = pthread_attr_init(&attr);
        if (!err) {
            err = pthread_attr_setstacksize(&attr, 4u * 1024u * 1024u);
            if (!err) err = pthread_attr_set_qos_class_np(&attr, QOS_CLASS_USER_INTERACTIVE, 0);
            if (!err) err = pthread_create(&co->thread, &attr, coro_thread_entry, co);
            pthread_attr_destroy(&attr);
        }
        if (err) {
            rt_munmap(co->stack, co->stack_len);
            co->stack = 0;
            coro_reap(co, 0);
            c->eax = 0;
            rt_return(c);
            return 1;
        }
        co->started = 1;
    }

    pthread_mutex_lock(&co->lock);
    co->cpu.tid = c->tid;
    co->cpu.gs_base = c->gs_base;
    co->cpu.fcw = c->fcw;
    co->cpu.mxcsr = c->mxcsr;
    co->state = CORO_RUNNING;
    pthread_cond_signal(&co->cond);
    unsigned saved = rt_guest_suspend();
    while (co->state == CORO_RUNNING) pthread_cond_wait(&co->cond, &co->lock);
    int state = co->state;
    c->gs_base = co->cpu.gs_base;
    c->fcw = co->cpu.fcw;
    c->mxcsr = co->cpu.mxcsr;
    pthread_mutex_unlock(&co->lock);
    rt_guest_resume(saved);

    if (state == CORO_DONE || co->cancel_pending) {
        coro_reap(co, 1);
        c->eax = 0;
    } else {
        c->eax = 1;
    }
    rt_return(c);
    return 1;
}

int rt_native_coroutine_yield(CPU *c, uint32_t entry) {
    (void)entry;
    HostCoro *co = tls_active_coro;
    if (!co) { rt_return(c); return 1; }
    unsigned saved = rt_guest_suspend();
    pthread_mutex_lock(&co->lock);
    co->cpu.gs_base = c->gs_base;
    co->cpu.fcw = c->fcw;
    co->cpu.mxcsr = c->mxcsr;
    co->state = CORO_YIELDED;
    pthread_cond_signal(&co->cond);
    while (co->state == CORO_YIELDED) pthread_cond_wait(&co->cond, &co->lock);
    int state = co->state;
    c->tid = co->cpu.tid;
    c->gs_base = co->cpu.gs_base;
    c->fcw = co->cpu.fcw;
    c->mxcsr = co->cpu.mxcsr;
    pthread_mutex_unlock(&co->lock);
    if (state == CORO_CANCELLED) {
        tls_active_coro = NULL;
        pthread_exit(NULL);
    }
    rt_guest_resume(saved);
    rt_return(c);
    return 1;
}

int rt_native_coroutine_cancel(CPU *c, uint32_t entry) {
    (void)entry;
    int32_t id = (int32_t)R32(c->esp + 4);
    HostCoro *co = coro_find(id);
    if (co) {
        if (co->state == CORO_RUNNING) {
            co->cancel_pending = 1;
            coro_unlink(co);
        } else {
            coro_reap(co, 1);
        }
    }
    rt_return(c);
    return 1;
}

int rt_native_coroutine_is_active(CPU *c, uint32_t entry) {
    (void)entry;
    c->eax = tls_active_coro ? 1u : 0u;
    rt_return(c);
    return 1;
}

int rt_native_coroutine_current(CPU *c, uint32_t entry) {
    (void)entry;
    c->eax = tls_active_coro ? (uint32_t)tls_active_coro->id : 0u;
    rt_return(c);
    return 1;
}

int rt_native_coroutine_stack_depth(CPU *c, uint32_t entry) {
    (void)entry;
    HostCoro *co = tls_active_coro;
    c->eax = (co && co->stack_high > c->esp) ? (co->stack_high - c->esp) : 0u;
    rt_return(c);
    return 1;
}

int rt_native_coroutine_noop(CPU *c, uint32_t entry) {
    (void)entry;
    rt_return(c);
    return 1;
}

// Remise à zéro avec la mémoire invitée (rt_destroy) : adresses et bloc
// factice ne survivent pas à une réinitialisation.
void rt_native_destroy(void) {
    memset(&accessor, 0, sizeof(accessor));
    coro_destroy_all();
}

int rt_native_change_accessor(CPU *c, uint32_t entry) {
    if (accessor.entry != entry) {
        // Vérifié une fois par entrée : rt_guest_readable coûte un appel noyau,
        // et cette fonction sert à chaque NetworkStateChanged.
        static const uint8_t head[] = {0x8b, 0x44, 0x24, 0x04, 0x2b, 0x05}, tail[] = {0xc1, 0xf8, 0x04, 0xc3};
        uint32_t number_for_edict = entry + 12 + R32(entry + 8);   // call rel32 en entry+7
        accessor.entry = entry;
        accessor.valid = rt_guest_readable(number_for_edict) && rt_guest_readable(number_for_edict + 13) &&
                         !memcmp(GPTR(number_for_edict), head, sizeof(head)) &&
                         !memcmp(GPTR(number_for_edict + 10), tail, sizeof(tail));
        accessor.edicts_at = R32(number_for_edict + 6);
        accessor.infos_at = R32(entry + 14);
    }
    if (!accessor.valid) return 0;
    // [esp+4] : this (CVEngineServer), [esp+8] : l'edict.
    uint32_t edict = R32(c->esp + 8), edicts = R32(accessor.edicts_at), infos = R32(accessor.infos_at);
    if (edicts) {
        c->eax = infos + 4u * (uint32_t)((int32_t)(edict - edicts) >> 4);
    } else {
        if (!accessor.scratch) accessor.scratch = rt_alloc(16);
        if (!accessor.scratch) return 0;
        memset(GPTR(accessor.scratch), 0, 16);
        c->eax = accessor.scratch;
    }
    rt_return(c);
    return 1;
}
