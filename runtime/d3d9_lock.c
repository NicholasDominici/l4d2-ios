// Verrous Direct3D 9 (Lock, LockRect, LockBox) : rendre au jeu un pointeur
// invité sur la mémoire que la bibliothèque hôte a renvoyée.
//
// - Bibliothèque de la branche (d3d9metal_init) : sa mémoire de Lock vient
//   d'alloc_app, déjà dans l'espace invité ; l'adresse est rendue telle
//   quelle, comme le faisaient les thunks générés (un pointeur hors de
//   l'espace invité arrête le jeu, contrat non tenu).
// - Bibliothèque amont (libd3d9 de mtld3d) : la mémoire est la sienne, hors de
//   l'espace invité (en attendant une plage fournie par l'hôte,
//   athei/mtld3d#1248). Les pages hôtes qui couvrent la zone verrouillée sont
//   aliasées dans l'espace invité par vm_remap(copy = FALSE) : mêmes pages
//   physiques, donc écritures du jeu, lectures du GPU (MTLBuffer NoCopy) et
//   relectures écrites par les threads de la bibliothèque se voient des deux
//   côtés, sans copie. L'alias vit jusqu'au dernier Unlock de la même
//   sous-ressource, comme le pointeur en Direct3D 9 ; un objet détruit encore
//   verrouillé rend les siens.
//
// Tables et projections : sous le verrou invité, que ces fonctions tiennent
// (thread du jeu) en dehors des appels à la bibliothèque (D3D9_HOST).
#include "d3d9_bridge.h"
#include <mach/mach.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

// ---------------------------------------------------------------- alias
typedef struct { void *object; uint32_t sub, base, span; } Alias;   // base, span : plage invitée
// Interface du verrou : un niveau se verrouille par son conteneur
// (LockRect / LockBox avec niveau) ou par lui-même (surface, volume), et peut
// se déverrouiller par l'autre (cross_release).
enum { HELD_PLAIN, HELD_TEXTURE, HELD_CUBE, HELD_LEVEL };
typedef struct { void *object; uint32_t sub, count, kind; } Held;   // verrous en cours par sous-ressource

static Alias *aliases;
static Held *held;
static size_t alias_count, alias_capacity, held_count, held_capacity;

static int aliasing(void) { return rt_d3d9_abi() == RT_D3D9_ABI_UPSTREAM; }

static void *grow(void *array, size_t *capacity, size_t item) {
    size_t next = *capacity ? 2 * *capacity : 64;
    void *bigger = realloc(array, next * item);
    if (!bigger) abort();
    *capacity = next;
    return bigger;
}

static void hold(void *object, uint32_t sub, uint32_t kind) {
    for (size_t i = 0; i < held_count; ++i)
        if (held[i].object == object && held[i].sub == sub) { ++held[i].count; return; }
    if (held_count == held_capacity) held = grow(held, &held_capacity, sizeof(*held));
    held[held_count++] = (Held){object, sub, 1, kind};
}
static int is_held(const void *object, uint32_t sub) {
    for (size_t i = 0; i < held_count; ++i)
        if (held[i].object == object && held[i].sub == sub) return 1;
    return 0;
}

// Rend les alias de object (de la sous-ressource sub, ou de toutes si every).
// Les entrées sortent toutes de la table avant le premier rt_munmap : rien ici
// ne cède le verrou invité, mais un rebalayage après une cession prendrait
// l'alias neuf d'un autre thread si cela changeait.
static void unmap_aliases(void *object, uint32_t sub, int every) {
    size_t n = 0;
    for (size_t j = 0; j < alias_count; ++j)
        if (aliases[j].object == object && (every || aliases[j].sub == sub)) ++n;
    if (!n) return;
    Alias *gone = malloc(n * sizeof(*gone));
    if (!gone) abort();
    n = 0;
    for (size_t j = 0; j < alias_count;) {
        if (aliases[j].object != object || (!every && aliases[j].sub != sub)) { ++j; continue; }
        gone[n++] = aliases[j];
        aliases[j] = aliases[--alias_count];
    }
    for (size_t k = 0; k < n; ++k)
        if (rt_munmap(gone[k].base, gone[k].span))
            fprintf(stderr, "d3d9: releasing lock alias %#x (+%#x) failed\n", gone[k].base, gone[k].span);
    free(gone);
}

// Dernier Unlock de la sous-ressource : ses alias sont rendus.
static void release(void *object, uint32_t sub) {
    size_t i = 0;
    while (i < held_count && !(held[i].object == object && held[i].sub == sub)) ++i;
    if (i == held_count || --held[i].count) return;
    held[i] = held[--held_count];
    unmap_aliases(object, sub, 0);
}

// Objet hôte détruit (dernier Release) : verrous oubliés, alias rendus. Sans
// cela, un objet créé ensuite à la même adresse hériterait de ses comptes.
void d3d9_lock_forget(void *object) {
    if (!held_count && !alias_count) return;
    for (size_t i = 0; i < held_count;)
        if (held[i].object == object) held[i] = held[--held_count];
        else ++i;
    unmap_aliases(object, 0, 1);
}

static int in_guest(const void *bits) {
    uintptr_t p = (uintptr_t)bits, base = (uintptr_t)M;
    return p >= base && p - base < RT_VM_END;
}

// Adresse invitée de [bits, bits + length) : telle quelle si elle y est
// déjà ; sinon (ABI amont) par un alias des pages hôtes qui la couvrent.
static uint32_t guest_view(CPU *c, void *object, uint32_t sub, void *bits, size_t length) {
    uintptr_t p = (uintptr_t)bits, base = (uintptr_t)M;
    if (p >= base && p - base + length <= RT_VM_END) return (uint32_t)(p - base);
    if (!aliasing()) return d3d9_guest_pointer(c, bits);   // branche : contrat alloc_app non tenu, arrêt explicite
    if (!length) length = 1;
    size_t page = (size_t)rt_host_page_size();
    uintptr_t first = p & ~(uintptr_t)(page - 1);
    size_t span = ((p + length - first) + page - 1) & ~(page - 1);
    if (span > UINT32_MAX / 2) rt_trapf(c, "D3D9 bridge: lock of more than 2 GiB");
    uint32_t guest = rt_mmap(NULL, 0, (uint32_t)span, 3 /* PROT_READ|PROT_WRITE */, 0x22 /* MAP_PRIVATE|MAP_ANON */, -1, 0);
    if (guest == UINT32_MAX) rt_trapf(c, "D3D9 bridge: guest address space exhausted by a lock alias");
    vm_address_t target = (vm_address_t)GPTR(guest);
    vm_prot_t current, maximum;
    kern_return_t kr = vm_remap(mach_task_self(), &target, span, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(),
                                (vm_address_t)first, FALSE, &current, &maximum, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS)
        rt_trapf(c, "D3D9 bridge: vm_remap of lock memory %p (+%#zx) failed: %s", bits, length, mach_error_string(kr));
    static int announced;
    if (!announced) {
        announced = 1;
        fprintf(stderr, "d3d9: lock memory is the library's own, aliased into guest memory (vm_remap)\n");
    }
    if (alias_count == alias_capacity) aliases = grow(aliases, &alias_capacity, sizeof(*aliases));
    aliases[alias_count++] = (Alias){object, sub, guest, (uint32_t)span};
    return guest + (uint32_t)(p - first);
}

// ---------------------------------------------------------------- tailles
enum { FMT_NV12 = 0x3231564e, FMT_YV12 = 0x32315659, FMT_DXT1 = 0x31545844, FMT_DXT2 = 0x32545844, FMT_DXT3 = 0x33545844,
       FMT_DXT4 = 0x34545844, FMT_DXT5 = 0x35545844, FMT_ATI1 = 0x31495441, FMT_ATI2 = 0x32495441 };

// Octets par bloc et côté du bloc (1 pour les formats non compressés).
// 0 : format inconnu.
static uint32_t block_bytes(uint32_t format, uint32_t *side) {
    *side = 1;
    switch (format) {
    case FMT_DXT1: case FMT_ATI1: *side = 4; return 8;
    case FMT_DXT2: case FMT_DXT3: case FMT_DXT4: case FMT_DXT5: case FMT_ATI2: *side = 4; return 16;
    case 27: case 28: case 41: case 50: case 52: return 1;   // R3G3B2, A8, P8, L8, A4L4
    case 23: case 24: case 25: case 26: case 29: case 30: case 40: case 51: case 60: case 61: case 70: case 73:
    case 80: case 81: case 111: case 117:
        return 2;   // R5G6B5 .. X4R4G4B4, A8P8, A8L8, V8U8, L6V5U5, D16_LOCKABLE, D15S1, D16, L16, R16F, CxV8U8
    case 20: return 3;   // R8G8B8
    case 21: case 22: case 31: case 32: case 33: case 34: case 35: case 62: case 63: case 64: case 67: case 71:
    case 75: case 77: case 79: case 82: case 112: case 114:
        return 4;   // A8R8G8B8 .. A2R10G10B10, X8L8V8U8, Q8W8V8U8, V16U16, A2W10V10U10, D32, D24S8, D24X8,
                    // D24X4S4, D32F_LOCKABLE, G16R16F, R32F
    case 36: case 110: case 113: case 115: return 8;   // A16B16G16R16, Q16W16V16U16, A16B16G16R16F, G32R32F
    case 116: return 16;                                  // A32B32G32R32F
    default: return 0;
    }
}

// Longueur de la zone verrouillée, du premier octet rendu au dernier :
// rows lignes (de blocs) de pitch octets, la dernière réduite à sa largeur.
// Disposition de mtld3d (texture_staging::level_lock_layout, planar_yuv) :
// - ATI2 : un octet par texel, lignes de texels, le pointeur d'un
//   sous-rectangle à y * pitch + x (format::locks_byte_per_texel), en
//   LockRect comme en LockBox (tranche = pitch * hauteur, e2e ati2.rs).
// - NV12 / YV12 : luminance puis ceil(height / 2) lignes de chrominance au même
//   pitch, une seule allocation ; un sous-rectangle (aligné 2×2, pool DEFAULT)
//   pointe à top * pitch + left et la zone court jusqu'à la fin de l'allocation.
static size_t rect_length(uint32_t format, uint32_t pitch, uint32_t width, uint32_t height, const int32_t *rect) {
    uint32_t left = rect ? (uint32_t)rect[0] : 0, top = rect ? (uint32_t)rect[1] : 0;
    if (format == FMT_NV12 || format == FMT_YV12) {
        size_t total = (size_t)pitch * (height + (height + 1) / 2), offset = (size_t)top * pitch + left;
        return total > offset ? total - offset : 1;
    }
    uint32_t side, bytes = block_bytes(format, &side);
    if (format == FMT_ATI2) side = 1, bytes = 1;
    if (!bytes) {
        // Format inconnu : lignes entières sans rectangle (la mémoire du
        // niveau en a au moins autant) ; avec un rectangle, quatre octets
        // par pixel, signalé une fois.
        static int logged;
        if (rect && !logged) { logged = 1; fprintf(stderr, "d3d9: lock alias of format %#x sized as 4 bytes per pixel\n", format); }
        if (!rect) return (size_t)pitch * (height ? height : 1);
        bytes = 4;
    }
    uint32_t right = rect ? (uint32_t)rect[2] : width, bottom = rect ? (uint32_t)rect[3] : height;
    if (right <= left || bottom <= top) return 1;
    uint32_t rows = (bottom - top + side - 1) / side, row = (right - left + side - 1) / side * bytes;
    return (size_t)pitch * (rows - 1) + row;
}

typedef struct { uint32_t Format, Type, Usage, Pool, MultiSampleType, MultiSampleQuality, Width, Height; } SurfaceDesc;
typedef struct { uint32_t Format, Type, Usage, Pool, Width, Height, Depth; } VolumeDesc;
typedef struct { uint32_t Format, Type, Usage, Pool, Size, Fvf; } BufferDesc;   // l'index buffer s'arrête à Size

// ---------------------------------------------------------------- méthodes
typedef int32_t (*DescFn)(void *, void *);
typedef int32_t (*LevelDescFn)(void *, uint32_t, void *);

// Description nécessaire à la taille d'un alias : sans elle, la zone serait sous-estimée.
static void need(CPU *c, int32_t hr) {
    if (hr < 0) rt_trapf(c, "D3D9 bridge: GetDesc failed while sizing a lock alias");
}
static int needs_alias(int32_t hr, const void *bits) { return hr >= 0 && bits && !in_guest(bits) && aliasing(); }
static void note_lock(int32_t hr, void *self, uint32_t sub, uint32_t kind) {
    if (hr >= 0 && aliasing()) hold(self, sub, kind);
}

static void buffer_lock(CPU *c, void *self, uint32_t a) {
    uint32_t offset = R32(a + 0), size = R32(a + 4), g_data = R32(a + 8), flags = R32(a + 12);
    void *bits = NULL, **out = d3d9_out_slot(c, g_data) ? &bits : NULL;
    int32_t hr = D3D9_HOST(((int32_t (*)(void *, uint32_t, uint32_t, void **, uint32_t))D3D9_VTBL(self)[
        D3D9_SLOT_IDirect3DVertexBuffer9_Lock])(self, offset, size, out, flags));
    uint32_t guest = 0;
    if (hr >= 0 && bits) {
        size_t length = size;
        if (!length && needs_alias(hr, bits)) {   // 0 : jusqu'à la fin du tampon
            BufferDesc desc = {0};
            need(c, D3D9_HOST(((DescFn)D3D9_VTBL(self)[D3D9_SLOT_IDirect3DVertexBuffer9_GetDesc])(self, &desc)));
            length = desc.Size > offset ? desc.Size - offset : 1;
        }
        guest = guest_view(c, self, 0, bits, length);
    }
    note_lock(hr, self, 0, HELD_PLAIN);
    if (g_data) W32(g_data, hr >= 0 ? guest : 0);
    c->eax = (uint32_t)hr;
}
_Static_assert(D3D9_SLOT_IDirect3DTexture9_GetSurfaceLevel == D3D9_SLOT_IDirect3DVolumeTexture9_GetVolumeLevel, "level slots");
// Niveau sub du conteneur (GetSurfaceLevel / GetVolumeLevel, ou
// GetCubeMapSurface avec sub = face << 16 | niveau). Seule l'adresse sert :
// la référence prise est rendue aussitôt (le conteneur garde ses niveaux).
static void *level_of(void *container, uint32_t kind, uint32_t sub) {
    void *level = NULL;
    int32_t hr = kind == HELD_CUBE
        ? D3D9_HOST(((int32_t (*)(void *, uint32_t, uint32_t, void **))D3D9_VTBL(container)[
              D3D9_SLOT_IDirect3DCubeTexture9_GetCubeMapSurface])(container, sub >> 16, sub & 0xffff, &level))
        : D3D9_HOST(((int32_t (*)(void *, uint32_t, void **))D3D9_VTBL(container)[
              D3D9_SLOT_IDirect3DTexture9_GetSurfaceLevel])(container, sub, &level));
    if (hr < 0 || !level) return NULL;
    D3D9_HOST(((uint32_t (*)(void *))D3D9_VTBL(level)[2])(level));
    return level;
}
// Unlock par l'autre interface que le Lock (Texture9::LockRect puis
// Surface9::UnlockRect du même niveau, ou l'inverse) : la sous-ressource est
// la même, son verrou est rendu. Les candidats sont copiés avant les appels à
// la bibliothèque (qui relâchent le verrou invité) ; release recherche à nouveau.
static void cross_release(void *self, uint32_t sub, uint32_t kind) {
    size_t n = 0;
    if (kind == HELD_LEVEL) {   // self est un niveau : verrou pris par son conteneur ?
        void *parent = (void *)d3d9_parent_of(self);
        if (!parent) return;
        for (size_t i = 0; i < held_count; ++i)
            if (held[i].object == parent && (held[i].kind == HELD_TEXTURE || held[i].kind == HELD_CUBE)) ++n;
        Held *candidates = n ? malloc(n * sizeof(*candidates)) : NULL;
        if (n && !candidates) abort();
        n = 0;
        for (size_t i = 0; i < held_count; ++i)
            if (held[i].object == parent && (held[i].kind == HELD_TEXTURE || held[i].kind == HELD_CUBE)) candidates[n++] = held[i];
        for (size_t i = 0; i < n; ++i)
            if (level_of(parent, candidates[i].kind, candidates[i].sub) == self) { release(parent, candidates[i].sub); break; }
        free(candidates);
    } else if (kind == HELD_TEXTURE || kind == HELD_CUBE) {   // self est un conteneur : verrou pris par le niveau ?
        for (size_t i = 0; i < held_count && !n; ++i)
            if (held[i].kind == HELD_LEVEL && d3d9_parent_of(held[i].object) == self) n = 1;
        void *level = n ? level_of(self, kind, sub) : NULL;
        if (level && is_held(level, 0)) release(level, 0);
    }
}
static void unlock(CPU *c, void *self, uint32_t slot, uint32_t sub, uint32_t kind, int arguments, uint32_t a0, uint32_t a1) {
    int32_t hr;
    if (arguments == 0) hr = D3D9_HOST(((int32_t (*)(void *))D3D9_VTBL(self)[slot])(self));
    else if (arguments == 1) hr = D3D9_HOST(((int32_t (*)(void *, uint32_t))D3D9_VTBL(self)[slot])(self, a0));
    else hr = D3D9_HOST(((int32_t (*)(void *, uint32_t, uint32_t))D3D9_VTBL(self)[slot])(self, a0, a1));
    if (hr >= 0 && held_count) {
        if (is_held(self, sub)) release(self, sub);
        else cross_release(self, sub, kind);
    }
    c->eax = (uint32_t)hr;
}

_Static_assert(D3D9_SLOT_IDirect3DVertexBuffer9_Lock == D3D9_SLOT_IDirect3DIndexBuffer9_Lock &&
               D3D9_SLOT_IDirect3DVertexBuffer9_GetDesc == D3D9_SLOT_IDirect3DIndexBuffer9_GetDesc &&
               D3D9_SLOT_IDirect3DVertexBuffer9_Unlock == D3D9_SLOT_IDirect3DIndexBuffer9_Unlock, "buffer slots");
void d3d9_manual_IDirect3DVertexBuffer9_Lock(CPU *c, void *self, uint32_t a) { buffer_lock(c, self, a); }
void d3d9_manual_IDirect3DIndexBuffer9_Lock(CPU *c, void *self, uint32_t a) { buffer_lock(c, self, a); }
void d3d9_manual_IDirect3DVertexBuffer9_Unlock(CPU *c, void *self, uint32_t a) {
    (void)a; unlock(c, self, D3D9_SLOT_IDirect3DVertexBuffer9_Unlock, 0, HELD_PLAIN, 0, 0, 0);
}
void d3d9_manual_IDirect3DIndexBuffer9_Unlock(CPU *c, void *self, uint32_t a) {
    (void)a; unlock(c, self, D3D9_SLOT_IDirect3DIndexBuffer9_Unlock, 0, HELD_PLAIN, 0, 0, 0);
}

// LockRect commun : desc donne format et taille du niveau (lue seulement pour un alias).
static void rect_lock(CPU *c, void *self, uint32_t sub, uint32_t kind, uint32_t g_locked, uint32_t g_rect, const SurfaceDesc *desc,
                      int32_t hr, const D3d9HostLocked *locked) {
    uint32_t guest = 0;
    if (hr >= 0 && locked->pBits) {
        // La taille ne sert qu'à un alias (desc n'est lue que pour lui).
        const int32_t *rect = g_rect ? (const int32_t *)d3d9_in(c, g_rect, 16) : NULL;
        size_t length = needs_alias(hr, locked->pBits)
            ? rect_length(desc->Format, (uint32_t)locked->Pitch, desc->Width, desc->Height, rect) : 0;
        guest = guest_view(c, self, sub, locked->pBits, length);
    }
    note_lock(hr, self, sub, kind);
    if (g_locked) {
        W32(g_locked, hr >= 0 ? (uint32_t)locked->Pitch : 0);
        W32(g_locked + 4, hr >= 0 ? guest : 0);
    }
    c->eax = (uint32_t)hr;
}

void d3d9_manual_IDirect3DTexture9_LockRect(CPU *c, void *self, uint32_t a) {
    uint32_t level = R32(a + 0), g_locked = R32(a + 4), g_rect = R32(a + 8), flags = R32(a + 12);
    D3d9HostLocked locked; void *a_locked = d3d9_locked_in(c, g_locked, &locked, 8);
    if (!a_locked) memset(&locked, 0, sizeof(locked));
    void *a_rect = d3d9_in(c, g_rect, 16);
    int32_t hr = D3D9_HOST(((int32_t (*)(void *, uint32_t, void *, void *, uint32_t))D3D9_VTBL(self)[
        D3D9_SLOT_IDirect3DTexture9_LockRect])(self, level, a_locked, a_rect, flags));
    SurfaceDesc desc = {0};
    if (needs_alias(hr, locked.pBits))
        need(c, D3D9_HOST(((LevelDescFn)D3D9_VTBL(self)[D3D9_SLOT_IDirect3DTexture9_GetLevelDesc])(self, level, &desc)));
    rect_lock(c, self, level, HELD_TEXTURE, g_locked, g_rect, &desc, hr, &locked);
}
void d3d9_manual_IDirect3DTexture9_UnlockRect(CPU *c, void *self, uint32_t a) {
    uint32_t level = R32(a + 0);
    unlock(c, self, D3D9_SLOT_IDirect3DTexture9_UnlockRect, level, HELD_TEXTURE, 1, level, 0);
}
void d3d9_manual_IDirect3DCubeTexture9_LockRect(CPU *c, void *self, uint32_t a) {
    uint32_t face = R32(a + 0), level = R32(a + 4), g_locked = R32(a + 8), g_rect = R32(a + 12), flags = R32(a + 16);
    D3d9HostLocked locked; void *a_locked = d3d9_locked_in(c, g_locked, &locked, 8);
    if (!a_locked) memset(&locked, 0, sizeof(locked));
    void *a_rect = d3d9_in(c, g_rect, 16);
    int32_t hr = D3D9_HOST(((int32_t (*)(void *, uint32_t, uint32_t, void *, void *, uint32_t))D3D9_VTBL(self)[
        D3D9_SLOT_IDirect3DCubeTexture9_LockRect])(self, face, level, a_locked, a_rect, flags));
    SurfaceDesc desc = {0};
    if (needs_alias(hr, locked.pBits))
        need(c, D3D9_HOST(((LevelDescFn)D3D9_VTBL(self)[D3D9_SLOT_IDirect3DCubeTexture9_GetLevelDesc])(self, level, &desc)));
    rect_lock(c, self, face << 16 | level, HELD_CUBE, g_locked, g_rect, &desc, hr, &locked);
}
void d3d9_manual_IDirect3DCubeTexture9_UnlockRect(CPU *c, void *self, uint32_t a) {
    uint32_t face = R32(a + 0), level = R32(a + 4);
    unlock(c, self, D3D9_SLOT_IDirect3DCubeTexture9_UnlockRect, face << 16 | level, HELD_CUBE, 2, face, level);
}
void d3d9_manual_IDirect3DSurface9_LockRect(CPU *c, void *self, uint32_t a) {
    uint32_t g_locked = R32(a + 0), g_rect = R32(a + 4), flags = R32(a + 8);
    D3d9HostLocked locked; void *a_locked = d3d9_locked_in(c, g_locked, &locked, 8);
    if (!a_locked) memset(&locked, 0, sizeof(locked));
    void *a_rect = d3d9_in(c, g_rect, 16);
    int32_t hr = D3D9_HOST(((int32_t (*)(void *, void *, void *, uint32_t))D3D9_VTBL(self)[
        D3D9_SLOT_IDirect3DSurface9_LockRect])(self, a_locked, a_rect, flags));
    SurfaceDesc desc = {0};
    if (needs_alias(hr, locked.pBits))
        need(c, D3D9_HOST(((DescFn)D3D9_VTBL(self)[D3D9_SLOT_IDirect3DSurface9_GetDesc])(self, &desc)));
    rect_lock(c, self, 0, HELD_LEVEL, g_locked, g_rect, &desc, hr, &locked);
}
void d3d9_manual_IDirect3DSurface9_UnlockRect(CPU *c, void *self, uint32_t a) {
    (void)a; unlock(c, self, D3D9_SLOT_IDirect3DSurface9_UnlockRect, 0, HELD_LEVEL, 0, 0, 0);
}

// LockBox : SlicePitch par tranche, puis comme un rectangle.
static void box_lock(CPU *c, void *self, uint32_t sub, uint32_t kind, uint32_t g_locked, uint32_t g_box, const VolumeDesc *desc,
                     int32_t hr, const D3d9HostLocked *locked) {
    uint32_t guest = 0;
    if (hr >= 0 && locked->pBits && needs_alias(hr, locked->pBits)) {
        const uint32_t *box = g_box ? (const uint32_t *)d3d9_in(c, g_box, 24) : NULL;   // Left Top Right Bottom Front Back
        int32_t rect[4] = {box ? (int32_t)box[0] : 0, box ? (int32_t)box[1] : 0, box ? (int32_t)box[2] : (int32_t)desc->Width,
                           box ? (int32_t)box[3] : (int32_t)desc->Height};
        uint32_t depth = box ? (box[5] > box[4] ? box[5] - box[4] : 1) : (desc->Depth ? desc->Depth : 1);
        size_t length = (size_t)(uint32_t)locked->SlicePitch * (depth - 1) +
                        rect_length(desc->Format, (uint32_t)locked->Pitch, desc->Width, desc->Height, rect);
        guest = guest_view(c, self, sub, locked->pBits, length);
    } else if (hr >= 0 && locked->pBits) {
        guest = guest_view(c, self, sub, locked->pBits, 0);
    }
    note_lock(hr, self, sub, kind);
    if (g_locked) {
        W32(g_locked, hr >= 0 ? (uint32_t)locked->Pitch : 0);
        W32(g_locked + 4, hr >= 0 ? (uint32_t)locked->SlicePitch : 0);
        W32(g_locked + 8, hr >= 0 ? guest : 0);
    }
    c->eax = (uint32_t)hr;
}
void d3d9_manual_IDirect3DVolumeTexture9_LockBox(CPU *c, void *self, uint32_t a) {
    uint32_t level = R32(a + 0), g_locked = R32(a + 4), g_box = R32(a + 8), flags = R32(a + 12);
    D3d9HostLocked locked; void *a_locked = d3d9_locked_in(c, g_locked, &locked, 12);
    if (!a_locked) memset(&locked, 0, sizeof(locked));
    void *a_box = d3d9_in(c, g_box, 24);
    int32_t hr = D3D9_HOST(((int32_t (*)(void *, uint32_t, void *, void *, uint32_t))D3D9_VTBL(self)[
        D3D9_SLOT_IDirect3DVolumeTexture9_LockBox])(self, level, a_locked, a_box, flags));
    VolumeDesc desc = {0};
    if (needs_alias(hr, locked.pBits))
        need(c, D3D9_HOST(((LevelDescFn)D3D9_VTBL(self)[D3D9_SLOT_IDirect3DVolumeTexture9_GetLevelDesc])(self, level, &desc)));
    box_lock(c, self, level, HELD_TEXTURE, g_locked, g_box, &desc, hr, &locked);
}
void d3d9_manual_IDirect3DVolumeTexture9_UnlockBox(CPU *c, void *self, uint32_t a) {
    uint32_t level = R32(a + 0);
    unlock(c, self, D3D9_SLOT_IDirect3DVolumeTexture9_UnlockBox, level, HELD_TEXTURE, 1, level, 0);
}
void d3d9_manual_IDirect3DVolume9_LockBox(CPU *c, void *self, uint32_t a) {
    uint32_t g_locked = R32(a + 0), g_box = R32(a + 4), flags = R32(a + 8);
    D3d9HostLocked locked; void *a_locked = d3d9_locked_in(c, g_locked, &locked, 12);
    if (!a_locked) memset(&locked, 0, sizeof(locked));
    void *a_box = d3d9_in(c, g_box, 24);
    int32_t hr = D3D9_HOST(((int32_t (*)(void *, void *, void *, uint32_t))D3D9_VTBL(self)[
        D3D9_SLOT_IDirect3DVolume9_LockBox])(self, a_locked, a_box, flags));
    VolumeDesc desc = {0};
    if (needs_alias(hr, locked.pBits))
        need(c, D3D9_HOST(((DescFn)D3D9_VTBL(self)[D3D9_SLOT_IDirect3DVolume9_GetDesc])(self, &desc)));
    box_lock(c, self, 0, HELD_LEVEL, g_locked, g_box, &desc, hr, &locked);
}
void d3d9_manual_IDirect3DVolume9_UnlockBox(CPU *c, void *self, uint32_t a) {
    (void)a; unlock(c, self, D3D9_SLOT_IDirect3DVolume9_UnlockBox, 0, HELD_LEVEL, 0, 0, 0);
}
