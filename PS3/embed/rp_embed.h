// C interface to RPCS3 running inside another process, without its Qt window.
#pragma once
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RP_API __attribute__((visibility("default")))

// One finished frame, 4 bytes per pixel. Called from the render thread.
typedef void (*rp_video_callback)(const void* pixels, int width, int height, int pitch, int is_bgra, void* user);

enum
{
	RP_UP = 1 << 0, RP_DOWN = 1 << 1, RP_LEFT = 1 << 2, RP_RIGHT = 1 << 3,
	RP_CROSS = 1 << 4, RP_CIRCLE = 1 << 5, RP_SQUARE = 1 << 6, RP_TRIANGLE = 1 << 7,
	RP_L1 = 1 << 8, RP_R1 = 1 << 9, RP_L2 = 1 << 10, RP_R2 = 1 << 11,
	RP_L3 = 1 << 12, RP_R3 = 1 << 13, RP_START = 1 << 14, RP_SELECT = 1 << 15, RP_PS = 1 << 16,
};

// Emulator data goes in $RPCS3_CONFIG_DIR/rpcs3: set it before loading the
// library. Returns 1 once the game is running; otherwise 0 and a message.
RP_API int rp_start(const char* game_path, rp_video_callback video, void* user, char* error, int error_size);

// Sticks are 0..255 with 128 at rest, up and left being 0. Port 0 is always plugged.
RP_API void rp_set_pad(int port, uint32_t buttons, uint8_t lx, uint8_t ly, uint8_t rx, uint8_t ry, uint8_t l2, uint8_t r2);

// 48 kHz, stereo, signed 16 bit. Returns the number of frames written.
RP_API int rp_read_audio(int16_t* out, int frames);

// What the emulator is busy with, if anything: compiling the game's code takes minutes the first time and no
// frame arrives meanwhile. Returns 0 when idle. done/total are 0 while the amount of work is not known yet.
RP_API int rp_progress(char* what, int what_size, int* done, int* total);

RP_API void rp_set_paused(int paused);
RP_API int rp_is_running(void);
RP_API void rp_stop(void);

#ifdef __cplusplus
}
#endif
