// C interface between the OpenEmu core and Dolphin, built as libdolphin_oe.dylib.
// Dolphin runs headless on its Metal backend: frames, audio and input are exchanged through here.
#pragma once

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define OE_DOLPHIN_API __attribute__((visibility("default")))

// Controls of a GameCube pad or a Wii Remote + Nunchuk, for oe_dolphin_set_input().
enum {
    OE_GC_A, OE_GC_B, OE_GC_X, OE_GC_Y, OE_GC_Z, OE_GC_START,
    OE_GC_UP, OE_GC_DOWN, OE_GC_LEFT, OE_GC_RIGHT,
    OE_GC_MAIN_X, OE_GC_MAIN_Y,         // -1...1, +Y is up
    OE_GC_C_X, OE_GC_C_Y,               // -1...1, +Y is up
    OE_GC_TRIGGER_L, OE_GC_TRIGGER_R,   // 0...1
    // Wii Remote (+ Nunchuk). Buttons are 0 or 1.
    OE_WII_A, OE_WII_B, OE_WII_ONE, OE_WII_TWO, OE_WII_MINUS, OE_WII_PLUS, OE_WII_HOME,
    OE_WII_UP, OE_WII_DOWN, OE_WII_LEFT, OE_WII_RIGHT,
    OE_WII_C, OE_WII_Z, OE_WII_SHAKE,
    OE_WII_NUN_X, OE_WII_NUN_Y,         // Nunchuk stick, -1...1, +Y is up
    OE_WII_PTR_X, OE_WII_PTR_Y,         // IR pointer, -1...1, +Y is up
    OE_CONTROL_COUNT
};

// sys_dir: Dolphin's "Sys" directory itself. user_dir: Dolphin's user directory.
OE_DOLPHIN_API bool oe_dolphin_init(const char *sys_dir, const char *user_dir);
// Starts the emulation threads and returns at once.
OE_DOLPHIN_API bool oe_dolphin_boot(const char *game_path);
OE_DOLPHIN_API bool oe_dolphin_is_running(void);
// Stops the game and shuts Dolphin down.
OE_DOLPHIN_API void oe_dolphin_shutdown(void);
OE_DOLPHIN_API void oe_dolphin_set_paused(bool paused);
OE_DOLPHIN_API void oe_dolphin_reset(void);

// Video: copies the newest RGBA frame into dst (at most dst_height rows of dst_stride bytes).
// Returns true if it is a new frame since the last call. Size is that of the latest frame, 0 if none.
OE_DOLPHIN_API bool oe_dolphin_copy_frame(uint8_t *dst, int dst_stride, int dst_height);
OE_DOLPHIN_API void oe_dolphin_frame_size(int *width, int *height);

// Audio: interleaved 16-bit stereo. Returns the number of frames written.
OE_DOLPHIN_API int oe_dolphin_audio_rate(void);
OE_DOLPHIN_API int oe_dolphin_pull_audio(int16_t *stereo, int max_frames);

// Internal resolution as a multiple of the native 640x480 (1..6), valid before and during a game.
OE_DOLPHIN_API void oe_dolphin_set_scale(int scale);

OE_DOLPHIN_API void oe_dolphin_set_input(int port, int control, float value);

OE_DOLPHIN_API bool oe_dolphin_save_state(const char *path);
OE_DOLPHIN_API bool oe_dolphin_load_state(const char *path);

#ifdef __cplusplus
}
#endif
