// OpenEmuCC: C API around Cemu (Wii U emulator, MPL-2.0) so it can run without its wxWidgets GUI.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Called on a GPU completion thread for every presented frame; pixels are BGRA8, valid only during the call.
// isPad is 1 for the GamePad screen (only delivered after cemu_embed_set_pad_enabled(1)), 0 for the TV.
typedef void (*cemu_video_cb)(const void* pixels, int width, int height, int bytesPerRow, int isPad, void* user);

#define CEMU_TV_WIDTH 1280
#define CEMU_TV_HEIGHT 720
#define CEMU_PAD_WIDTH 854
#define CEMU_PAD_HEIGHT 480

// GamePad buttons for cemu_embed_set_input
enum {
	CEMU_BTN_A = 1 << 0, CEMU_BTN_B = 1 << 1, CEMU_BTN_X = 1 << 2, CEMU_BTN_Y = 1 << 3,
	CEMU_BTN_L = 1 << 4, CEMU_BTN_R = 1 << 5, CEMU_BTN_ZL = 1 << 6, CEMU_BTN_ZR = 1 << 7,
	CEMU_BTN_PLUS = 1 << 8, CEMU_BTN_MINUS = 1 << 9, CEMU_BTN_HOME = 1 << 10,
	CEMU_BTN_UP = 1 << 11, CEMU_BTN_DOWN = 1 << 12, CEMU_BTN_LEFT = 1 << 13, CEMU_BTN_RIGHT = 1 << 14,
	CEMU_BTN_STICK_L = 1 << 15, CEMU_BTN_STICK_R = 1 << 16,
};

// dataDir: read-only folder holding Cemu's "resources" and "gameProfiles".
// userDir: writable folder (settings.xml, keys.txt, mlc01, shader caches).
// width/height: size of the TV output the renderer produces. Returns 0 on success.
int cemu_embed_init(const char* dataDir, const char* userDir, int width, int height);

void cemu_embed_set_video_callback(cemu_video_cb cb, void* user);

// Prepares and starts a title (.wux .wud .wua .wuhb .rpx or a folder). Returns 0 on success.
int cemu_embed_launch(const char* gamePath);

// Pulls up to `frames` stereo 48 kHz interleaved int16 frames. Returns the frames actually written.
size_t cemu_embed_read_audio(int16_t* dst, size_t frames);

// GamePad state, may be called from any thread at any time. Sticks are in [-1, 1], positive y is up.
void cemu_embed_set_input(uint32_t buttons, float leftX, float leftY, float rightX, float rightY);

// Touch on the GamePad screen, x and y in [0, 1] from its top-left corner; down = 0 lifts the finger.
void cemu_embed_set_touch(int down, float x, float y);

// Also render the GamePad screen (delivered through the video callback with isPad = 1).
void cemu_embed_set_pad_enabled(int enabled);

// Stops the game (it waits for the next frame) and silences audio until resumed.
void cemu_embed_set_paused(int paused);

// Last error text (empty when none). Pointer stays valid until the next call into the API.
const char* cemu_embed_last_error(void);

void cemu_embed_shutdown(void);

#ifdef __cplusplus
}
#endif
