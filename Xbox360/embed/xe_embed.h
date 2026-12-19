// OpenEmuCC: C API around Xenia Edge (Xbox 360 emulator, BSD-3-Clause) so it
// can run without its wxWidgets GUI.
#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Called on a Metal completion thread for every frame the game presents; pixels
// are RGBA8, valid only during the call.
typedef void (*xe_embed_video_cb)(const void* pixels, int width, int height,
                                  int bytesPerRow, void* user);

// Buttons for xe_embed_set_input: the XInput bit values.
enum {
  XE_BTN_UP = 0x0001, XE_BTN_DOWN = 0x0002, XE_BTN_LEFT = 0x0004,
  XE_BTN_RIGHT = 0x0008, XE_BTN_START = 0x0010, XE_BTN_BACK = 0x0020,
  XE_BTN_LS = 0x0040, XE_BTN_RS = 0x0080, XE_BTN_LB = 0x0100,
  XE_BTN_RB = 0x0200, XE_BTN_GUIDE = 0x0400, XE_BTN_A = 0x1000,
  XE_BTN_B = 0x2000, XE_BTN_X = 0x4000, XE_BTN_Y = 0x8000,
};

#define XE_EMBED_PLAYERS 4

// storageDir: writable folder for settings, profile, saves, shader cache and
// logs. Returns 0 on success. Once per process.
int xe_embed_init(const char* storageDir);

void xe_embed_set_video_callback(xe_embed_video_cb cb, void* user);

// Starts a title (.iso, .xex, .zar, or an extracted/STFS package). Blocks until
// it is running or has failed. Returns 0 on success.
int xe_embed_launch(const char* gamePath);

// Pulls up to `frames` stereo 48 kHz interleaved int16 frames. Returns the
// frames written. The game's audio waits on this, so it also paces the game.
size_t xe_embed_read_audio(int16_t* dst, size_t frames);

// Gamepad state of one player (0-3), from any thread. Triggers in [0, 1],
// sticks in [-1, 1] with positive y up.
void xe_embed_set_input(int player, uint16_t buttons, float leftTrigger,
                        float rightTrigger, float leftX, float leftY,
                        float rightX, float rightY);

// Stops the game at its next frame and silences audio until resumed.
void xe_embed_set_paused(int paused);

// Last error text (empty when none). Valid until the next call into the API.
const char* xe_embed_last_error(void);

// Stops delivering frames and audio. The engine cannot be torn down in-process
// (Xenia itself leaves with quick_exit), so the host process must exit next.
void xe_embed_shutdown(void);

#ifdef __cplusplus
}
#endif
