// Native iOS Portal 2 Setup, Files Importer, and Steam Auto-Downloader UI.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Presents the interactive Setup / Steam Login / Files Importer screen on the main thread
// when required game data is missing at launch, blocking cleanly via CFRunLoop until
// Documents/game, Documents/linux, and Documents/prep are ready.
void rt_ios_present_game_setup_blocking(const char *app_name,
                                        const char *game_id,
                                        const char *documents_dir);

// Presents the Setup / Steam Login / Files Importer screen modally from the in-game
// Aperture OS Settings sheet (non-blocking).
void rt_ios_present_game_setup_from_settings(void);

#ifdef __cplusplus
}
#endif
