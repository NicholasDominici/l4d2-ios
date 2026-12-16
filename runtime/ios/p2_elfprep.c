// On-device i386 ELF32 static relocation preparer (C port of tools/gameprep.py + tools/elfprep.py).
#include "p2_elfprep.h"
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <mach-o/dyld.h>

#define THUNK_BASE    0xF0000000u
#define THUNK_STRIDE  0x10u
#define SHIMDATA_BASE 0xE0000000u

#define R_386_NONE         0u
#define R_386_32           1u
#define R_386_PC32         2u
#define R_386_COPY         5u
#define R_386_GLOB_DAT     6u
#define R_386_JMP_SLOT     7u
#define R_386_RELATIVE     8u
#define R_386_TLS_DTPMOD32 35u
#define R_386_TLS_DTPOFF32 36u

typedef struct {
    uint32_t type, off, vaddr, paddr, filesz, memsz, flags, align;
} ElfPhdr;

typedef struct {
    uint32_t name_off, type, flags, addr, off, size, link, info, addralign, entsize;
    const char *name;
} ElfShdr;

typedef struct {
    const char *name;
    uint32_t value, size;
    uint8_t bind, type, visibility;
    uint16_t shndx;
} ElfSym;

typedef struct {
    const char *name;
    uint32_t value;
    uint32_t size;
    uint16_t shndx;
    uint8_t bind, type, visibility;
} ExportEntry;

typedef struct {
    char *rel_path;
    char *full_path;
    char name[128];
    uint32_t base;
    uint32_t modid;
    uint8_t *data;
    size_t data_len;
    uint16_t e_type;
    ElfPhdr *loads;
    size_t load_count;
    char **needed;
    size_t needed_count;
    int has_dt_strtab, has_dt_rel, has_dt_relsz, has_dt_jmprel, has_dt_pltrelsz;
    int has_dt_symbolic, has_dt_flags;
    uint32_t dt_strtab, dt_rel, dt_relsz, dt_jmprel, dt_pltrelsz, dt_flags;
    ElfSym *dynsyms;
    size_t dynsym_count;
    ExportEntry *exports;
    size_t export_count;
    // Hash table mapping export name -> index in exports[] (size = hash_cap, power of 2)
    int *export_hash;
    size_t export_hash_cap;
    size_t *scope;
    size_t scope_count;
} PrepMod;

typedef struct {
    char *name;
    uint32_t addr;
    uint32_t size;
} StrAddrEntry;

typedef struct {
    StrAddrEntry *items;
    size_t count, cap;
    int *buckets;
    size_t bucket_cap;
} StrAddrMap;

static void set_err(char *buf, size_t sz, const char *fmt, const char *arg) {
    if (!buf || !sz) return;
    if (arg) snprintf(buf, sz, fmt, arg);
    else snprintf(buf, sz, "%s", fmt);
}

static uint16_t rd16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static uint32_t fnv1a(const char *s) {
    uint32_t h = 2166136261u;
    for (; *s; ++s) {
        h ^= (uint8_t)*s;
        h *= 16777619u;
    }
    return h;
}

static void map_init(StrAddrMap *m) { memset(m, 0, sizeof(*m)); }

static void map_free(StrAddrMap *m) {
    for (size_t i = 0; i < m->count; ++i) free(m->items[i].name);
    free(m->items);
    free(m->buckets);
    memset(m, 0, sizeof(*m));
}

static int map_rehash(StrAddrMap *m, size_t new_cap) {
    int *b = malloc(new_cap * sizeof(int));
    if (!b) return -1;
    for (size_t i = 0; i < new_cap; ++i) b[i] = -1;
    size_t mask = new_cap - 1;
    for (size_t i = 0; i < m->count; ++i) {
        size_t slot = fnv1a(m->items[i].name) & mask;
        while (b[slot] >= 0) slot = (slot + 1) & mask;
        b[slot] = (int)i;
    }
    free(m->buckets);
    m->buckets = b;
    m->bucket_cap = new_cap;
    return 0;
}

static StrAddrEntry *map_find(const StrAddrMap *m, const char *name) {
    if (!m->bucket_cap) return NULL;
    size_t mask = m->bucket_cap - 1;
    size_t slot = fnv1a(name) & mask;
    while (m->buckets[slot] >= 0) {
        StrAddrEntry *e = &m->items[m->buckets[slot]];
        if (!strcmp(e->name, name)) return e;
        slot = (slot + 1) & mask;
    }
    return NULL;
}

static StrAddrEntry *map_insert(StrAddrMap *m, const char *name, uint32_t addr, uint32_t size) {
    if (m->count == m->cap) {
        size_t nc = m->cap ? m->cap * 2 : 256;
        StrAddrEntry *ni = realloc(m->items, nc * sizeof(*ni));
        if (!ni) return NULL;
        m->items = ni;
        m->cap = nc;
    }
    if ((m->count + 1) * 2 >= m->bucket_cap) {
        size_t nb = m->bucket_cap ? m->bucket_cap * 2 : 512;
        if (map_rehash(m, nb)) return NULL;
    }
    char *dup = strdup(name);
    if (!dup) return NULL;
    size_t idx = m->count++;
    m->items[idx].name = dup;
    m->items[idx].addr = addr;
    m->items[idx].size = size;
    size_t mask = m->bucket_cap - 1;
    size_t slot = fnv1a(dup) & mask;
    while (m->buckets[slot] >= 0) slot = (slot + 1) & mask;
    m->buckets[slot] = (int)idx;
    return &m->items[idx];
}

static int mod_v2o(const PrepMod *m, uint32_t va, size_t *out_off) {
    for (size_t i = 0; i < m->load_count; ++i) {
        const ElfPhdr *p = &m->loads[i];
        if (va >= p->vaddr && va < p->vaddr + p->filesz) {
            size_t off = (size_t)p->off + (size_t)(va - p->vaddr);
            if (off < m->data_len) {
                *out_off = off;
                return 1;
            }
        }
    }
    return 0;
}

static const char *mod_cstr(const PrepMod *m, size_t off) {
    if (off >= m->data_len) return "";
    // Ensure NUL terminated within data_len
    if (!memchr(m->data + off, 0, m->data_len - off)) return "";
    return (const char *)(m->data + off);
}

static const ExportEntry *mod_find_export(const PrepMod *m, const char *name) {
    if (!m->export_hash_cap) return NULL;
    size_t mask = m->export_hash_cap - 1;
    size_t slot = fnv1a(name) & mask;
    while (m->export_hash[slot] >= 0) {
        const ExportEntry *e = &m->exports[m->export_hash[slot]];
        if (!strcmp(e->name, name)) return e;
        slot = (slot + 1) & mask;
    }
    return NULL;
}

static void mod_free(PrepMod *m) {
    free(m->rel_path);
    free(m->full_path);
    free(m->data);
    free(m->loads);
    for (size_t i = 0; i < m->needed_count; ++i) free(m->needed[i]);
    free(m->needed);
    free(m->dynsyms);
    free(m->exports);
    free(m->export_hash);
    free(m->scope);
    memset(m, 0, sizeof(*m));
}

static int mod_load(PrepMod *m, const char *full_path, const char *rel_path, char *errbuf, size_t errsz) {
    memset(m, 0, sizeof(*m));
    m->full_path = strdup(full_path);
    m->rel_path = strdup(rel_path);
    const char *slash = strrchr(full_path, '/');
    snprintf(m->name, sizeof(m->name), "%s", slash ? slash + 1 : full_path);

    FILE *f = fopen(full_path, "rb");
    if (!f) { set_err(errbuf, errsz, "Cannot open %s", full_path); return -1; }
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return -1; }
    long sz = ftell(f);
    if (sz < 52) { fclose(f); set_err(errbuf, errsz, "Truncated ELF: %s", m->name); return -1; }
    rewind(f);
    m->data = malloc((size_t)sz);
    if (!m->data) { fclose(f); set_err(errbuf, errsz, "Out of memory reading %s", m->name); return -1; }
    if (fread(m->data, 1, (size_t)sz, f) != (size_t)sz) {
        fclose(f); set_err(errbuf, errsz, "Read failed: %s", m->name); return -1;
    }
    fclose(f);
    m->data_len = (size_t)sz;

    const uint8_t *d = m->data;
    if (memcmp(d, "\x7f""ELF", 4) != 0 || d[4] != 1) {
        set_err(errbuf, errsz, "Not ELF32: %s", m->name); return -1;
    }
    m->e_type = rd16(d + 16);
    uint16_t e_machine = rd16(d + 18);
    if (e_machine != 3) { set_err(errbuf, errsz, "Not i386 ELF: %s", m->name); return -1; }
    uint32_t e_phoff = rd32(d + 28);
    uint32_t e_shoff = rd32(d + 32);
    uint16_t e_phentsize = rd16(d + 42);
    uint16_t e_phnum = rd16(d + 44);
    uint16_t e_shentsize = rd16(d + 46);
    uint16_t e_shnum = rd16(d + 48);
    uint16_t e_shstrndx = rd16(d + 50);

    if ((size_t)e_phoff + (size_t)e_phnum * e_phentsize > m->data_len ||
        (size_t)e_shoff + (size_t)e_shnum * e_shentsize > m->data_len ||
        e_shstrndx >= e_shnum) {
        set_err(errbuf, errsz, "Corrupt ELF headers: %s", m->name); return -1;
    }

    // Parse program headers
    m->loads = calloc(e_phnum ? e_phnum : 1, sizeof(ElfPhdr));
    if (!m->loads) return -1;
    int has_dyn = 0;
    ElfPhdr dyn_ph = {0};
    for (uint16_t i = 0; i < e_phnum; ++i) {
        const uint8_t *p = d + e_phoff + (size_t)i * e_phentsize;
        ElfPhdr ph = {
            rd32(p + 0), rd32(p + 4), rd32(p + 8), rd32(p + 12),
            rd32(p + 16), rd32(p + 20), rd32(p + 24), rd32(p + 28)
        };
        if (ph.type == 1) m->loads[m->load_count++] = ph;
        else if (ph.type == 2 && !has_dyn) { dyn_ph = ph; has_dyn = 1; }
    }
    if (!has_dyn) { set_err(errbuf, errsz, "Missing PT_DYNAMIC: %s", m->name); return -1; }

    // Parse section headers for .dynsym & .dynstr
    const uint8_t *shstr_p = d + e_shoff + (size_t)e_shstrndx * e_shentsize;
    uint32_t shstr_off = rd32(shstr_p + 16);
    uint32_t dynsym_off = 0, dynsym_sz = 0, dynstr_off = 0;
    int found_dynsym = 0, found_dynstr = 0;
    for (uint16_t i = 0; i < e_shnum; ++i) {
        const uint8_t *s = d + e_shoff + (size_t)i * e_shentsize;
        const char *sname = mod_cstr(m, (size_t)shstr_off + rd32(s + 0));
        if (!strcmp(sname, ".dynsym")) {
            dynsym_off = rd32(s + 16);
            dynsym_sz = rd32(s + 20);
            found_dynsym = 1;
        } else if (!strcmp(sname, ".dynstr")) {
            dynstr_off = rd32(s + 16);
            found_dynstr = 1;
        }
    }
    if (!found_dynsym || !found_dynstr) {
        set_err(errbuf, errsz, "Missing .dynsym/.dynstr: %s", m->name); return -1;
    }

    // Parse PT_DYNAMIC
    uint32_t *needed_offs = NULL;
    size_t needed_cap = 0;
    size_t dyn_o = dyn_ph.off;
    while (dyn_o + 8 <= m->data_len) {
        int32_t tag = (int32_t)rd32(d + dyn_o);
        uint32_t val = rd32(d + dyn_o + 4);
        dyn_o += 8;
        if (tag == 0) break;
        if (tag == 1) {
            if (m->needed_count == needed_cap) {
                size_t nc = needed_cap ? needed_cap * 2 : 16;
                uint32_t *nn = realloc(needed_offs, nc * sizeof(*nn));
                if (!nn) { free(needed_offs); return -1; }
                needed_offs = nn;
                needed_cap = nc;
            }
            needed_offs[m->needed_count++] = val;
        } else if (tag == 5 && !m->has_dt_strtab) { m->has_dt_strtab = 1; m->dt_strtab = val; }
        else if (tag == 17 && !m->has_dt_rel) { m->has_dt_rel = 1; m->dt_rel = val; }
        else if (tag == 18 && !m->has_dt_relsz) { m->has_dt_relsz = 1; m->dt_relsz = val; }
        else if (tag == 23 && !m->has_dt_jmprel) { m->has_dt_jmprel = 1; m->dt_jmprel = val; }
        else if (tag == 2 && !m->has_dt_pltrelsz) { m->has_dt_pltrelsz = 1; m->dt_pltrelsz = val; }
        else if (tag == 16 && !m->has_dt_symbolic) { m->has_dt_symbolic = 1; }
        else if (tag == 30 && !m->has_dt_flags) { m->has_dt_flags = 1; m->dt_flags = val; }
    }
    size_t strtab_off = 0;
    if (!m->has_dt_strtab || !mod_v2o(m, m->dt_strtab, &strtab_off)) {
        free(needed_offs);
        set_err(errbuf, errsz, "Invalid DT_STRTAB: %s", m->name);
        return -1;
    }
    if (m->needed_count) {
        m->needed = calloc(m->needed_count, sizeof(char *));
        if (!m->needed) { free(needed_offs); return -1; }
        for (size_t i = 0; i < m->needed_count; ++i) {
            m->needed[i] = strdup(mod_cstr(m, strtab_off + needed_offs[i]));
        }
    }
    free(needed_offs);

    // Parse .dynsym and build export hash table (last matching entry wins, matching Python dict comprehension)
    m->dynsym_count = dynsym_sz / 16;
    if (m->dynsym_count) {
        m->dynsyms = calloc(m->dynsym_count, sizeof(ElfSym));
        m->exports = calloc(m->dynsym_count, sizeof(ExportEntry));
        if (!m->dynsyms || !m->exports) return -1;
    }
    size_t hcap = 64;
    while (hcap < m->dynsym_count * 2 + 16) hcap <<= 1;
    m->export_hash = malloc(hcap * sizeof(int));
    if (!m->export_hash) return -1;
    for (size_t i = 0; i < hcap; ++i) m->export_hash[i] = -1;
    m->export_hash_cap = hcap;
    size_t hmask = hcap - 1;

    for (size_t i = 0; i < m->dynsym_count; ++i) {
        size_t o = (size_t)dynsym_off + i * 16;
        if (o + 16 > m->data_len) break;
        uint32_t nm = rd32(d + o + 0);
        uint32_t val = rd32(d + o + 4);
        uint32_t size = rd32(d + o + 8);
        uint8_t info = d[o + 12];
        uint8_t other = d[o + 13];
        uint16_t shndx = rd16(d + o + 14);
        ElfSym *s = &m->dynsyms[i];
        s->name = mod_cstr(m, (size_t)dynstr_off + nm);
        s->value = val;
        s->size = size;
        s->bind = info >> 4;
        s->type = info & 15u;
        s->visibility = other & 3u;
        s->shndx = shndx;

        if (s->shndx != 0 && s->name[0] &&
            (s->bind == 1 || s->bind == 2 || s->bind == 10) &&
            (s->visibility == 0 || s->visibility == 3)) {
            size_t slot = fnv1a(s->name) & hmask;
            int found = -1;
            while (m->export_hash[slot] >= 0) {
                if (!strcmp(m->exports[m->export_hash[slot]].name, s->name)) {
                    found = m->export_hash[slot];
                    break;
                }
                slot = (slot + 1) & hmask;
            }
            size_t eidx = (found >= 0) ? (size_t)found : m->export_count++;
            m->exports[eidx].name = s->name;
            m->exports[eidx].value = s->value;
            m->exports[eidx].size = s->size;
            m->exports[eidx].shndx = s->shndx;
            m->exports[eidx].bind = s->bind;
            m->exports[eidx].type = s->type;
            m->exports[eidx].visibility = s->visibility;
            if (found < 0) m->export_hash[slot] = (int)eidx;
        }
    }
    return 0;
}

static uint32_t mod_extent(const PrepMod *m) {
    uint32_t ext = 0;
    for (size_t i = 0; i < m->load_count; ++i) {
        uint32_t e = m->loads[i].vaddr + m->loads[i].memsz;
        if (e > ext) ext = e;
    }
    return ext;
}

typedef struct {
    const char *game_name;
    const char *program;
    const char *lib_dirs[3];
    const char *system_libs[3];
    const char *const *excluded;
    size_t excluded_count;
} GameSpec;

static const char *const kPortal2Excluded[] = {
    "bsppack.so", "crashhandler.so", "dedicated.so", "vrad_dll.so", "vvis_dll.so",
    "libsteam.so", "libdxvk_d3d9.so", "puzzlemaker_dll.so",
};
static const char *const kHl2Excluded[] = {
    "bsppack.so", "crashhandler.so", "dedicated.so", "vrad_dll.so", "vvis_dll.so",
    "libsteam.so", "libdxvk_d3d9.so",
    "vtex_dll.so", "libcef.so", "chromehtml.so", "libffmpegsumo.so", "ffmpegsumo.so",
    "libTelemetryX64.so", "libmimalloc.so", "libfreetype.so", "libfontconfig.so",
    "libharfbuzz.so", "sourcevr.so",
};
static const char *const kPortal1Excluded[] = {
    "bsppack.so", "crashhandler.so", "dedicated.so", "vrad_dll.so", "vvis_dll.so",
    "libsteam.so", "libdxvk_d3d9.so",
    "vtex_dll.so", "libcef.so", "chromehtml.so", "libffmpegsumo.so", "ffmpegsumo.so",
    "libTelemetryX64.so", "libTelemetryX86.so", "libmimalloc.so", "libfreetype.so",
    "libfontconfig.so", "libharfbuzz.so", "sourcevr.so", "libprofiler.so.0",
};
static const char *const kL4D2Excluded[] = {
    "bsppack.so", "crashhandler.so", "dedicated.so", "vrad_dll.so", "vvis_dll.so",
    "libsteam.so", "libdxvk_d3d9.so",
    "datacache_srv.so", "dedicated_srv.so", "engine_srv.so",
    "libtier0_srv.so", "libvstdlib_srv.so", "materialsystem_srv.so",
    "scenefilecache_srv.so", "shaderapiempty_srv.so",
    "soundemittersystem_srv.so", "studiorender_srv.so",
    "unitlib_srv.so", "vphysics_srv.so", "vscript_srv.so",
    "libcef.so", "chromehtml.so", "libsteamvalidateuseridtickets.so",
    "libfreetype2.so", "unitlib.so",
};

static const GameSpec *spec_for_game(const char *game_name) {
    static const GameSpec kSpecs[] = {
        {"portal2", "portal2_linux", {"bin/linux32", "portal2/bin/linux32", NULL}, {NULL, NULL, NULL},
         kPortal2Excluded, sizeof(kPortal2Excluded) / sizeof(*kPortal2Excluded)},
        {"hl2", "hl2_linux", {"bin", "hl2_complete/bin", NULL}, {NULL, NULL, NULL},
         kHl2Excluded, sizeof(kHl2Excluded) / sizeof(*kHl2Excluded)},
        {"portal1", "hl2_linux", {"bin", "portal/bin", NULL}, {NULL, NULL, NULL},
         kPortal1Excluded, sizeof(kPortal1Excluded) / sizeof(*kPortal1Excluded)},
        {"l4d2", "hl2_linux", {"bin", "left4dead2/bin", NULL}, {"libstdc++.so.6", "libgcc_s.so.1", NULL},
         kL4D2Excluded, sizeof(kL4D2Excluded) / sizeof(*kL4D2Excluded)},
    };
    const char *g = (game_name && *game_name) ? game_name : "portal2";
    for (size_t i = 0; i < sizeof(kSpecs) / sizeof(*kSpecs); ++i) {
        if (!strcmp(kSpecs[i].game_name, g)) return &kSpecs[i];
    }
    return &kSpecs[0];
}

static int is_excluded(const GameSpec *spec, const char *name) {
    for (size_t i = 0; i < spec->excluded_count; ++i) {
        if (!strcmp(spec->excluded[i], name)) return 1;
    }
    return 0;
}

typedef struct {
    char *rel;
    char *full;
    char name[128];
} FoundLib;

static int cmp_found_lib(const void *a, const void *b) {
    const FoundLib *la = (const FoundLib *)a;
    const FoundLib *lb = (const FoundLib *)b;
    // Python Path comparison compares path parts component-by-component.
    // Since paths are "<dir>/<filename>", compare directory first then filename.
    const char *sa = strrchr(la->rel, '/');
    const char *sb = strrchr(lb->rel, '/');
    size_t da = sa ? (size_t)(sa - la->rel) : 0;
    size_t db = sb ? (size_t)(sb - lb->rel) : 0;
    size_t dmin = da < db ? da : db;
    int r = memcmp(la->rel, lb->rel, dmin);
    if (r != 0) return r;
    if (da != db) return da < db ? -1 : 1;
    return strcmp(la->name, lb->name);
}

static int is_host_bridged_steam(const char *mod_name, const char *sym_name) {
    if (strncmp(mod_name, "libsteam_api", 12) != 0) return 0;
    return strncmp(sym_name, "SteamAPI_", 9) == 0 ||
           strncmp(sym_name, "SteamInternal_", 14) == 0 ||
           strncmp(sym_name, "SteamGameServer_", 16) == 0;
}

static int find_mod_by_name(const PrepMod *mods, size_t count, const char *name) {
    for (size_t i = 0; i < count; ++i) {
        if (!strcmp(mods[i].name, name)) return (int)i;
    }
    return -1;
}

static size_t bfs_order(const PrepMod *mods, size_t count, int start_idx, size_t *out) {
    if (start_idx < 0 || (size_t)start_idx >= count) return 0;
    uint8_t *seen = calloc(count, 1);
    size_t *queue = malloc(count * sizeof(size_t));
    if (!seen || !queue) { free(seen); free(queue); return 0; }
    size_t qh = 0, qt = 0, out_n = 0;
    seen[start_idx] = 1;
    queue[qt++] = (size_t)start_idx;
    while (qh < qt) {
        size_t cur = queue[qh++];
        out[out_n++] = cur;
        for (size_t i = 0; i < mods[cur].needed_count; ++i) {
            int dep = find_mod_by_name(mods, count, mods[cur].needed[i]);
            if (dep >= 0 && !seen[dep]) {
                seen[dep] = 1;
                queue[qt++] = (size_t)dep;
            }
        }
    }
    free(seen);
    free(queue);
    return out_n;
}

static const ExportEntry *definition_for(const PrepMod *mods, const PrepMod *m,
                                         const char *name, const PrepMod *skip,
                                         const PrepMod **out_owner) {
    for (size_t i = 0; i < m->scope_count; ++i) {
        const PrepMod *cand = &mods[m->scope[i]];
        if (cand == skip) continue;
        const ExportEntry *sym = mod_find_export(cand, name);
        if (!sym) continue;
        if (is_host_bridged_steam(cand->name, name)) continue;
        if (out_owner) *out_owner = cand;
        return sym;
    }
    return NULL;
}

static uint32_t lookup_symbol(const PrepMod *mods, const PrepMod *m,
                              const char *name, int weak, uint8_t kind, uint32_t size,
                              const PrepMod *skip,
                              StrAddrMap *imports, StrAddrMap *data_imports,
                              uint32_t *next_data_addr, int *err_flag,
                              char *errbuf, size_t errsz) {
    const PrepMod *owner = NULL;
    const ExportEntry *sym = definition_for(mods, m, name, skip, &owner);
    if (sym) {
        return sym->shndx == 0xfff1u ? sym->value : (owner->base + sym->value);
    }
    if (kind == 1 || !strcmp(name, "stdin") || !strcmp(name, "stdout") ||
        !strcmp(name, "stderr") || !strcmp(name, "environ") || !strcmp(name, "__environ")) {
        StrAddrEntry *e = map_find(data_imports, name);
        if (!e) {
            uint32_t sz = size > 4 ? size : 4;
            uint32_t addr = *next_data_addr;
            *next_data_addr += (sz + 15u) & ~15u;
            e = map_insert(data_imports, name, addr, sz);
            if (!e) { *err_flag = 1; return 0; }
        } else if (size > e->size) {
            *err_flag = 1;
            set_err(errbuf, errsz, "Inconsistent imported data object size: %s", name);
            return 0;
        }
        return e->addr;
    }
    if (weak && (!strncmp(name, "_ITM_", 5) || !strncmp(name, "_ZGTt", 5) || !strcmp(name, "__gmon_start__"))) {
        return 0;
    }
    StrAddrEntry *imp = map_find(imports, name);
    if (!imp) {
        uint32_t addr = THUNK_BASE + THUNK_STRIDE * (uint32_t)imports->count;
        imp = map_insert(imports, name, addr, 0);
        if (!imp) { *err_flag = 1; return 0; }
    }
    return imp->addr;
}

static int apply_rel_table(const PrepMod *mods, PrepMod *m, uint32_t rel_va, uint32_t rel_sz,
                           StrAddrMap *imports, StrAddrMap *data_imports,
                           uint32_t *next_data_addr, char *errbuf, size_t errsz) {
    size_t table_off = 0;
    if (!mod_v2o(m, rel_va, &table_off)) {
        set_err(errbuf, errsz, "Invalid relocation table in %s", m->name);
        return -1;
    }
    int symbolic = m->has_dt_symbolic || (m->has_dt_flags && (m->dt_flags & 2u));
    size_t nrels = rel_sz / 8;
    for (size_t i = 0; i < nrels; ++i) {
        size_t ro = table_off + i * 8;
        if (ro + 8 > m->data_len) break;
        uint32_t off = rd32(m->data + ro);
        uint32_t info = rd32(m->data + ro + 4);
        uint32_t typ = info & 0xffu;
        uint32_t si = info >> 8;
        if (typ == R_386_NONE) continue;
        uint32_t P = m->base + off;
        const ElfSym *sym = (si && si < m->dynsym_count) ? &m->dynsyms[si] : NULL;
        int err_flag = 0;
        if (typ == R_386_COPY) {
            if (sym) {
                (void)lookup_symbol(mods, m, sym->name, 0, sym->type, sym->size, m,
                                    imports, data_imports, next_data_addr, &err_flag, errbuf, errsz);
                if (err_flag) return -1;
            }
            continue;
        }
        size_t target_off = 0;
        if (!mod_v2o(m, off, &target_off) || target_off + 4 > m->data_len) {
            set_err(errbuf, errsz, "Relocation offset out of range in %s", m->name);
            return -1;
        }
        uint32_t A = rd32(m->data + target_off);
        if (typ == R_386_RELATIVE) {
            wr32(m->data + target_off, m->base + A);
            continue;
        }
        if (typ == R_386_TLS_DTPMOD32 || typ == R_386_TLS_DTPOFF32) {
            const PrepMod *owner = m;
            uint32_t tls_val = sym ? sym->value : 0;
            uint8_t tls_type = sym ? sym->type : 0;
            int has_tls_sym = sym != NULL;
            if (sym && sym->bind != 0 && sym->visibility != 1 && sym->visibility != 2 && sym->visibility != 3) {
                const PrepMod *def_owner = NULL;
                const ExportEntry *def = definition_for(mods, m, sym->name, NULL, &def_owner);
                if (def) {
                    owner = def_owner;
                    tls_val = def->value;
                    tls_type = def->type;
                    has_tls_sym = 1;
                } else if (sym->shndx == 0) {
                    set_err(errbuf, errsz, "Unresolved external TLS symbol: %s", sym->name);
                    return -1;
                }
            }
            if (typ == R_386_TLS_DTPMOD32) {
                wr32(m->data + target_off, owner->modid);
            } else {
                if (!has_tls_sym || tls_type != 6) {
                    set_err(errbuf, errsz, "Invalid TLS relocation in %s", m->name);
                    return -1;
                }
                wr32(m->data + target_off, A + tls_val);
            }
            continue;
        }
        int local = !sym || sym->bind == 0 ||
                    (sym->shndx != 0 && (symbolic || sym->visibility == 1 || sym->visibility == 2 || sym->visibility == 3));
        uint32_t S = 0;
        if (!sym) {
            S = 0;
        } else if (local) {
            S = sym->shndx == 0xfff1u ? sym->value : (m->base + sym->value);
        } else {
            S = lookup_symbol(mods, m, sym->name, sym->bind == 2, sym->type, sym->size, NULL,
                              imports, data_imports, next_data_addr, &err_flag, errbuf, errsz);
            if (err_flag) return -1;
        }
        if (typ == R_386_32) {
            wr32(m->data + target_off, S + A);
        } else if (typ == R_386_PC32) {
            wr32(m->data + target_off, S + A - P);
        } else if (typ == R_386_GLOB_DAT || typ == R_386_JMP_SLOT) {
            wr32(m->data + target_off, S);
        } else {
            set_err(errbuf, errsz, "Unsupported i386 relocation in %s", m->name);
            return -1;
        }
    }
    return 0;
}

static int ensure_dir(const char *path) {
    struct stat st;
    if (!stat(path, &st) && S_ISDIR(st.st_mode)) return 0;
    return mkdir(path, 0755);
}

// Exact Portal 2 depot 661 manifest 8940703274703023246 module sizes matching
// the statically lifted ARM64 binary (config/game-roots.json).
static const off_t kPortal2ExpectedEngineSize = 10355224;
static const off_t kPortal2ExpectedClientSize = 26277100;
// Exact Left 4 Dead 2 depot 554 manifest 6727840828467256899 module sizes matching
// the statically lifted ARM64 binary (config/l4d2-roots.json).
static const off_t kL4D2ExpectedEngineSize = 10440514;
static const off_t kL4D2ExpectedClientSize = 15246611;

static int elf_sizes_match(const char *engine_path, const char *client_path, off_t exp_engine, off_t exp_client) {
    struct stat est, cst;
    if (stat(engine_path, &est) != 0 || !S_ISREG(est.st_mode)) return 0;
    if (stat(client_path, &cst) != 0 || !S_ISREG(cst.st_mode)) return 0;
    return est.st_size == exp_engine && cst.st_size == exp_client;
}

static int find_system_lib(const char *linux_root, const char *name, char out[PATH_MAX]) {
    struct stat st;
    // 1. Bundled inside <App>.app/syslibs/ (open-source Debian i386 libstdc++ / libgcc_s)
    char exe[PATH_MAX];
    uint32_t sz = sizeof(exe);
    if (_NSGetExecutablePath(exe, &sz) == 0) {
        char *slash = strrchr(exe, '/');
        if (slash) {
            *slash = '\0';
            snprintf(out, PATH_MAX, "%s/syslibs/%s", exe, name);
            if (stat(out, &st) == 0 && S_ISREG(st.st_mode)) return 1;
        }
    }
    // 2. Fallback inside <linux_root>/syslibs/ or <linux_root>/bin/
    snprintf(out, PATH_MAX, "%s/syslibs/%s", linux_root, name);
    if (stat(out, &st) == 0 && S_ISREG(st.st_mode)) return 1;
    snprintf(out, PATH_MAX, "%s/bin/%s", linux_root, name);
    if (stat(out, &st) == 0 && S_ISREG(st.st_mode)) return 1;
    return 0;
}

int p2_elfprep_is_ready(const char *game_name, const char *out_dir) {
    if (!out_dir || !*out_dir) return 0;
    const GameSpec *spec = spec_for_game(game_name);
    const char *required[] = {spec->program, "libtier0.so", "engine.so", "client.so", "server.so"};
    for (size_t i = 0; i < sizeof(required) / sizeof(*required); ++i) {
        char path[PATH_MAX];
        struct stat st;
        snprintf(path, sizeof(path), "%s/%s", out_dir, required[i]);
        if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 4096) return 0;
    }
    for (int s = 0; spec->system_libs[s]; ++s) {
        char path[PATH_MAX];
        struct stat st;
        snprintf(path, sizeof(path), "%s/%s", out_dir, spec->system_libs[s]);
        if (stat(path, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 4096) return 0;
    }
    if (!strcmp(spec->game_name, "portal2")) {
        char ep[PATH_MAX], cp[PATH_MAX];
        snprintf(ep, sizeof(ep), "%s/engine.so", out_dir);
        snprintf(cp, sizeof(cp), "%s/client.so", out_dir);
        if (!elf_sizes_match(ep, cp, kPortal2ExpectedEngineSize, kPortal2ExpectedClientSize)) return 0;
    } else if (!strcmp(spec->game_name, "l4d2")) {
        char ep[PATH_MAX], cp[PATH_MAX];
        snprintf(ep, sizeof(ep), "%s/engine.so", out_dir);
        snprintf(cp, sizeof(cp), "%s/client.so", out_dir);
        if (!elf_sizes_match(ep, cp, kL4D2ExpectedEngineSize, kL4D2ExpectedClientSize)) return 0;
    }
    return 1;
}

int p2_elfprep_prepare(const char *game_name,
                       const char *linux_root,
                       const char *out_dir,
                       p2_elfprep_progress_fn progress_cb,
                       void *progress_ctx,
                       char *errbuf,
                       size_t errsz) {
    if (!linux_root || !*linux_root || !out_dir || !*out_dir) {
        set_err(errbuf, errsz, "Invalid linux_root or out_dir", NULL);
        return -1;
    }
    const GameSpec *spec = spec_for_game(game_name);
    if (!strcmp(spec->game_name, "portal2")) {
        char ep[PATH_MAX], cp[PATH_MAX];
        snprintf(ep, sizeof(ep), "%s/bin/linux32/engine.so", linux_root);
        snprintf(cp, sizeof(cp), "%s/portal2/bin/linux32/client.so", linux_root);
        if (!elf_sizes_match(ep, cp, kPortal2ExpectedEngineSize, kPortal2ExpectedClientSize)) {
            set_err(errbuf, errsz,
                    "Linux build (depot 661) version mismatch. Sign in with Steam to fetch the matching build, or run: download_depot 620 661 8940703274703023246",
                    NULL);
            return -1;
        }
    } else if (!strcmp(spec->game_name, "l4d2")) {
        char ep[PATH_MAX], cp[PATH_MAX];
        snprintf(ep, sizeof(ep), "%s/bin/engine.so", linux_root);
        snprintf(cp, sizeof(cp), "%s/left4dead2/bin/client.so", linux_root);
        if (!elf_sizes_match(ep, cp, kL4D2ExpectedEngineSize, kL4D2ExpectedClientSize)) {
            set_err(errbuf, errsz,
                    "Linux build (depot 554) version mismatch. Sign in with Steam to fetch the matching build, or run: download_depot 550 554 6727840828467256899",
                    NULL);
            return -1;
        }
    }

    // 1. Discover *.so in lib_dirs (deduplicating by basename, last wins like Python dict)
    FoundLib *found = NULL;
    size_t found_n = 0, found_cap = 0;
    for (int d = 0; spec->lib_dirs[d]; ++d) {
        char dirpath[PATH_MAX];
        snprintf(dirpath, sizeof(dirpath), "%s/%s", linux_root, spec->lib_dirs[d]);
        DIR *dp = opendir(dirpath);
        if (!dp) continue;
        struct dirent *de;
        while ((de = readdir(dp)) != NULL) {
            size_t nlen = strlen(de->d_name);
            if (nlen < 4 || strcmp(de->d_name + nlen - 3, ".so") != 0) continue;
            if (is_excluded(spec, de->d_name)) continue;
            char full[PATH_MAX], rel[PATH_MAX];
            snprintf(full, sizeof(full), "%s/%s", dirpath, de->d_name);
            snprintf(rel, sizeof(rel), "%s/%s", spec->lib_dirs[d], de->d_name);
            struct stat st;
            if (stat(full, &st) != 0 || !S_ISREG(st.st_mode)) continue;
            // Deduplicate by filename (match Python by_name = {p.name: p for p in paths})
            int existing = -1;
            for (size_t i = 0; i < found_n; ++i) {
                if (!strcmp(found[i].name, de->d_name)) { existing = (int)i; break; }
            }
            if (existing >= 0) {
                free(found[existing].rel);
                free(found[existing].full);
                found[existing].rel = strdup(rel);
                found[existing].full = strdup(full);
            } else {
                if (found_n == found_cap) {
                    size_t nc = found_cap ? found_cap * 2 : 64;
                    FoundLib *nf = realloc(found, nc * sizeof(*nf));
                    if (!nf) { closedir(dp); goto fail_found; }
                    found = nf;
                    found_cap = nc;
                }
                found[found_n].rel = strdup(rel);
                found[found_n].full = strdup(full);
                snprintf(found[found_n].name, sizeof(found[found_n].name), "%s", de->d_name);
                found_n++;
            }
        }
        closedir(dp);
    }
    // Also append required i386 system libraries (e.g., libstdc++.so.6, libgcc_s.so.1 for L4D2)
    for (int s = 0; spec->system_libs[s]; ++s) {
        char full[PATH_MAX];
        if (!find_system_lib(linux_root, spec->system_libs[s], full)) {
            set_err(errbuf, errsz, "Missing bundled i386 system library: %s", spec->system_libs[s]);
            goto fail_found;
        }
        if (found_n == found_cap) {
            size_t nc = found_cap ? found_cap * 2 : 64;
            FoundLib *nf = realloc(found, nc * sizeof(*nf));
            if (!nf) goto fail_found;
            found = nf;
            found_cap = nc;
        }
        char rel[PATH_MAX];
        snprintf(rel, sizeof(rel), "syslibs/%s", spec->system_libs[s]);
        found[found_n].rel = strdup(rel);
        found[found_n].full = strdup(full);
        snprintf(found[found_n].name, sizeof(found[found_n].name), "%s", spec->system_libs[s]);
        found_n++;
    }

    if (found_n == 0) {
        set_err(errbuf, errsz, "No Linux .so libraries found under %s", linux_root);
        goto fail_found;
    }

    // 2. Order libraries: priority list first (matches tools/gameprep.py exactly!), then remaining sorted by relative path
    static const char *const kPriority[] = {
        "libtier0.so", "libvstdlib.so", "libsteam_api.so", "libtogl.so",
        "libgcc_s.so.1", "libstdc++.so.6"
    };
    FoundLib *ordered = calloc(found_n + 1, sizeof(FoundLib));
    uint8_t *used = calloc(found_n, 1);
    if (!ordered || !used) { free(ordered); free(used); goto fail_found; }
    size_t ord_n = 0;
    for (size_t p = 0; p < sizeof(kPriority) / sizeof(*kPriority); ++p) {
        for (size_t i = 0; i < found_n; ++i) {
            if (!used[i] && !strcmp(found[i].name, kPriority[p])) {
                ordered[ord_n++] = found[i];
                used[i] = 1;
                break;
            }
        }
    }
    size_t rest_start = ord_n;
    for (size_t i = 0; i < found_n; ++i) {
        if (!used[i]) ordered[ord_n++] = found[i];
    }
    qsort(ordered + rest_start, ord_n - rest_start, sizeof(FoundLib), cmp_found_lib);
    free(used);
    free(found);
    found = NULL;

    // Append main program binary if present
    char prog_full[PATH_MAX];
    snprintf(prog_full, sizeof(prog_full), "%s/%s", linux_root, spec->program);
    struct stat pst;
    if (stat(prog_full, &pst) == 0 && S_ISREG(pst.st_mode)) {
        ordered[ord_n].rel = strdup(spec->program);
        ordered[ord_n].full = strdup(prog_full);
        snprintf(ordered[ord_n].name, sizeof(ordered[ord_n].name), "%s", spec->program);
        ord_n++;
    } else {
        set_err(errbuf, errsz, "Missing Linux executable %s in linux folder", spec->program);
        for (size_t i = 0; i < ord_n; ++i) { free(ordered[i].rel); free(ordered[i].full); }
        free(ordered);
        return -1;
    }

    // 3. Load all ELF32 modules and assign fixed base addresses
    PrepMod *mods = calloc(ord_n, sizeof(PrepMod));
    if (!mods) {
        for (size_t i = 0; i < ord_n; ++i) { free(ordered[i].rel); free(ordered[i].full); }
        free(ordered);
        return -1;
    }
    uint32_t base = 0x10000000u;
    for (size_t i = 0; i < ord_n; ++i) {
        if (mod_load(&mods[i], ordered[i].full, ordered[i].rel, errbuf, errsz) != 0) {
            for (size_t j = 0; j <= i; ++j) mod_free(&mods[j]);
            free(mods);
            for (size_t j = 0; j < ord_n; ++j) { free(ordered[j].rel); free(ordered[j].full); }
            free(ordered);
            return -1;
        }
        mods[i].modid = (uint32_t)(i + 1);
        int is_prog = (i == ord_n - 1 && !strcmp(mods[i].name, spec->program));
        uint32_t ext = mod_extent(&mods[i]);
        if (is_prog) {
            mods[i].base = (mods[i].e_type == 2) ? 0u : base;
            if (mods[i].base + ext > base) base = mods[i].base + ext;
        } else {
            mods[i].base = base;
            uint32_t step = (i + 1 <= 2) ? 0x1000000u : 0x100000u;
            base = (base + ext + step - 1u) & ~(step - 1u);
        }
    }
    for (size_t i = 0; i < ord_n; ++i) { free(ordered[i].rel); free(ordered[i].full); }
    free(ordered);

    if (base > 0x21000000u) {
        set_err(errbuf, errsz, "Prepared modules exceed guest virtual address space", NULL);
        for (size_t i = 0; i < ord_n; ++i) mod_free(&mods[i]);
        free(mods);
        return -1;
    }

    // 4. Build glibc-compatible global + local BFS lookup scopes
    int prog_idx = find_mod_by_name(mods, ord_n, spec->program);
    size_t *global_scope = malloc(ord_n * sizeof(size_t));
    size_t *local_tmp = malloc(ord_n * sizeof(size_t));
    uint8_t *in_scope = malloc(ord_n);
    if (!global_scope || !local_tmp || !in_scope) {
        free(global_scope); free(local_tmp); free(in_scope);
        for (size_t i = 0; i < ord_n; ++i) mod_free(&mods[i]);
        free(mods);
        return -1;
    }
    size_t global_n = bfs_order(mods, ord_n, prog_idx, global_scope);
    for (size_t i = 0; i < ord_n; ++i) {
        memset(in_scope, 0, ord_n);
        mods[i].scope = malloc(ord_n * sizeof(size_t));
        if (!mods[i].scope) {
            free(global_scope); free(local_tmp); free(in_scope);
            for (size_t j = 0; j < ord_n; ++j) mod_free(&mods[j]);
            free(mods);
            return -1;
        }
        size_t sn = 0;
        for (size_t g = 0; g < global_n; ++g) {
            mods[i].scope[sn++] = global_scope[g];
            in_scope[global_scope[g]] = 1;
        }
        size_t ln = bfs_order(mods, ord_n, (int)i, local_tmp);
        for (size_t l = 0; l < ln; ++l) {
            if (!in_scope[local_tmp[l]]) {
                mods[i].scope[sn++] = local_tmp[l];
                in_scope[local_tmp[l]] = 1;
            }
        }
        mods[i].scope_count = sn;
    }
    free(global_scope);
    free(local_tmp);
    free(in_scope);

    // 5. Apply all relocations and write relocated images to out_dir
    if (ensure_dir(out_dir) != 0) {
        set_err(errbuf, errsz, "Cannot create output directory: %s", out_dir);
        for (size_t i = 0; i < ord_n; ++i) mod_free(&mods[i]);
        free(mods);
        return -1;
    }

    StrAddrMap imports, data_imports;
    map_init(&imports);
    map_init(&data_imports);
    uint32_t next_data_addr = SHIMDATA_BASE;

    int rc = 0;
    for (size_t i = 0; i < ord_n; ++i) {
        if (progress_cb) progress_cb(progress_ctx, (int)i, (int)ord_n, mods[i].name);
        if (mods[i].has_dt_rel && mods[i].has_dt_relsz && mods[i].dt_relsz > 0) {
            if (apply_rel_table(mods, &mods[i], mods[i].dt_rel, mods[i].dt_relsz,
                                &imports, &data_imports, &next_data_addr, errbuf, errsz) != 0) {
                rc = -1;
                break;
            }
        }
        if (mods[i].has_dt_jmprel && mods[i].has_dt_pltrelsz && mods[i].dt_pltrelsz > 0) {
            if (apply_rel_table(mods, &mods[i], mods[i].dt_jmprel, mods[i].dt_pltrelsz,
                                &imports, &data_imports, &next_data_addr, errbuf, errsz) != 0) {
                rc = -1;
                break;
            }
        }
        char dst[PATH_MAX], tmp[PATH_MAX];
        snprintf(dst, sizeof(dst), "%s/%s", out_dir, mods[i].name);
        snprintf(tmp, sizeof(tmp), "%s/.%s.tmp", out_dir, mods[i].name);
        FILE *of = fopen(tmp, "wb");
        if (!of) {
            set_err(errbuf, errsz, "Cannot write %s", dst);
            rc = -1;
            break;
        }
        size_t wrote = fwrite(mods[i].data, 1, mods[i].data_len, of);
        int close_rc = fclose(of);
        if (wrote != mods[i].data_len || close_rc != 0 || rename(tmp, dst) != 0) {
            remove(tmp);
            set_err(errbuf, errsz, "Failed writing %s", dst);
            rc = -1;
            break;
        }
    }
    if (rc == 0 && progress_cb) progress_cb(progress_ctx, (int)ord_n, (int)ord_n, "Done");

    map_free(&imports);
    map_free(&data_imports);
    for (size_t i = 0; i < ord_n; ++i) mod_free(&mods[i]);
    free(mods);
    return rc;

fail_found:
    for (size_t i = 0; i < found_n; ++i) { free(found[i].rel); free(found[i].full); }
    free(found);
    return -1;
}
