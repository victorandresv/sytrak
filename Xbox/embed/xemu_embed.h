// xemu without a window: the host pulls video and audio and pushes the pad.
// One emulator per process (QEMU keeps its state in globals).
#ifndef XEMU_EMBED_H
#define XEMU_EMBED_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define XEMU_EMBED_API __attribute__((visibility("default")))

// Same bits as xemu's CONTROLLER_BUTTON_* (checked in xemu_embed.c).
enum {
    XEMU_PAD_A = 1 << 0, XEMU_PAD_B = 1 << 1, XEMU_PAD_X = 1 << 2, XEMU_PAD_Y = 1 << 3,
    XEMU_PAD_LEFT = 1 << 4, XEMU_PAD_UP = 1 << 5, XEMU_PAD_RIGHT = 1 << 6, XEMU_PAD_DOWN = 1 << 7,
    XEMU_PAD_BACK = 1 << 8, XEMU_PAD_START = 1 << 9, XEMU_PAD_WHITE = 1 << 10, XEMU_PAD_BLACK = 1 << 11,
    XEMU_PAD_LSTICK = 1 << 12, XEMU_PAD_RSTICK = 1 << 13, XEMU_PAD_GUIDE = 1 << 14,
};

typedef struct {
    const char *data_dir; // ends in '/': eeprom, shader cache and settings go here
    const char *bootrom;  // MCPX boot ROM, 512 bytes (may be NULL or "")
    const char *flashrom; // BIOS
    const char *hdd;      // qcow2 disk image (may be NULL or "")
    const char *dvd;      // game image (may be NULL or "")
} xemu_embed_files;

// BGRA, 4 bytes per pixel, tightly packed; bottom_up rows start with the lowest line of the picture.
typedef void (*xemu_embed_video_cb)(const void *pixels, int width, int height, int bottom_up, void *user);

XEMU_EMBED_API int xemu_embed_start(const xemu_embed_files *files); // 0 on success
XEMU_EMBED_API const char *xemu_embed_error(void);
XEMU_EMBED_API void xemu_embed_set_video_callback(xemu_embed_video_cb cb, void *user);
// Signed 16 bit stereo at 48 kHz. Returns the bytes written. The emulator waits when nobody reads.
XEMU_EMBED_API int xemu_embed_read_audio(void *dst, int max_bytes);
// axes: left trigger, right trigger (0..32767), left x, left y, right x, right y (-32768..32767, +y up)
XEMU_EMBED_API void xemu_embed_set_pad(uint16_t buttons, const int16_t axes[6]);
XEMU_EMBED_API void xemu_embed_set_paused(int paused);
XEMU_EMBED_API void xemu_embed_reset(void); // the console's reset button
XEMU_EMBED_API void xemu_embed_stop(void);

#ifdef __cplusplus
}
#endif
#endif
