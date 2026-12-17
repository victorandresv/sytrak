// OpenEmuCC: C API around Cemu (Wii U emulator, MPL-2.0) so it can run without its wxWidgets GUI.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Called on a GPU completion thread for every presented frame; pixels are BGRA8, valid only during the call.
typedef void (*cemu_video_cb)(const void* pixels, int width, int height, int bytesPerRow, void* user);

// dataDir: read-only folder holding Cemu's "resources" and "gameProfiles".
// userDir: writable folder (settings.xml, keys.txt, mlc01, shader caches).
// width/height: size of the TV output the renderer produces. Returns 0 on success.
int cemu_embed_init(const char* dataDir, const char* userDir, int width, int height);

void cemu_embed_set_video_callback(cemu_video_cb cb, void* user);

// Prepares and starts a title (.wux .wud .wua .wuhb .rpx or a folder). Returns 0 on success.
int cemu_embed_launch(const char* gamePath);

// Pulls up to `frames` stereo 48 kHz interleaved int16 frames. Returns the frames actually written.
size_t cemu_embed_read_audio(int16_t* dst, size_t frames);

// Last error text (empty when none). Pointer stays valid until the next call into the API.
const char* cemu_embed_last_error(void);

void cemu_embed_shutdown(void);

#ifdef __cplusplus
}
#endif
