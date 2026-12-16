// On-device i386 ELF32 static relocation preparer (C port of tools/gameprep.py + tools/elfprep.py).
// Allows iOS/iPadOS players to import or download Steam's Linux depot directly without needing a Mac
// to pre-generate Documents/prep/.
#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef void (*p2_elfprep_progress_fn)(void *ctx, int done, int total, const char *module_name);

// Prepares all required Linux i386 ELF modules for `game_name` ("portal2", "hl2", or "portal1")
// from `linux_root` into `out_dir`, applying fixed base addresses and all dynamic relocations
// byte-for-byte identically to tools/gameprep.py + tools/elfprep.py.
// Returns 0 on success, -1 on error (with details written to errbuf if non-NULL).
int p2_elfprep_prepare(const char *game_name,
                       const char *linux_root,
                       const char *out_dir,
                       p2_elfprep_progress_fn progress_cb,
                       void *progress_ctx,
                       char *errbuf,
                       size_t errsz);

// Returns 1 if `out_dir` already contains the required prepared main binary and core modules
// for `game_name`, else 0.
int p2_elfprep_is_ready(const char *game_name, const char *out_dir);

#ifdef __cplusplus
}
#endif
