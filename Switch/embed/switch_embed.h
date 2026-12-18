// OpenEmuCC: Ryubing (a Nintendo Switch emulator written in C#) as a library without a window.
//
// libswitch_embed.dylib hosts the .NET runtime with hostfxr and forwards each call to Ryujinx.Embed.dll.
// Every function that returns int returns 0 on success and -1 on failure; ryu_embed_last_error() says why.
#ifndef SWITCH_EMBED_H
#define SWITCH_EMBED_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// A finished frame: BGRA, top row first, `bytesPerRow` apart. Valid only during the call.
// Called on the emulator's render thread, about 60 times a second.
typedef void (*ryu_video_cb)(const void* pixels, int width, int height, int bytesPerRow, void* user);

// Same bits as Ryubing's ControllerKeys.
enum {
    RYU_BTN_A = 1 << 0, RYU_BTN_B = 1 << 1, RYU_BTN_X = 1 << 2, RYU_BTN_Y = 1 << 3,
    RYU_BTN_STICK_L = 1 << 4, RYU_BTN_STICK_R = 1 << 5, RYU_BTN_L = 1 << 6, RYU_BTN_R = 1 << 7,
    RYU_BTN_ZL = 1 << 8, RYU_BTN_ZR = 1 << 9, RYU_BTN_PLUS = 1 << 10, RYU_BTN_MINUS = 1 << 11,
    RYU_BTN_LEFT = 1 << 12, RYU_BTN_UP = 1 << 13, RYU_BTN_RIGHT = 1 << 14, RYU_BTN_DOWN = 1 << 15,
};

// dotnetRoot: a .NET 10 install (it holds host/fxr and shared/Microsoft.NETCore.App).
// managedDir: the folder with Ryujinx.Embed.dll, its dependencies and libMoltenVK.dylib.
// dataDir:    Ryubing's data folder; it needs system/prod.keys (and title.keys) and bis/system with the firmware.
int  ryu_embed_init(const char* dotnetRoot, const char* managedDir, const char* dataDir);
void ryu_embed_set_video_callback(ryu_video_cb callback, void* user);

// Loads an .xci/.nsp/.nca/.nro and starts it on its own threads; returns once the game is loaded.
// width/height: size of the surface Vulkan presents into (the game itself renders at 1080p docked).
int  ryu_embed_launch(const char* gamePath, int width, int height);

// Moves queued PCM into dst (up to maxBytes) and returns the byte count. Call it often: the emulated
// audio renderer only goes on once its buffers have been consumed. Format: see ryu_embed_audio_format.
int  ryu_embed_read_audio(void* dst, int maxBytes);
void ryu_embed_audio_format(int* sampleRate, int* channels, int* bytesPerSample);

// Player 1, a Pro Controller. Sticks run from -1 to 1 with +Y up.
void ryu_embed_set_input(uint32_t buttons, float leftX, float leftY, float rightX, float rightY);
// The touch screen. x and y run from 0 to 1 from the top-left corner of the picture.
void ryu_embed_set_touch(int down, float x, float y);
void ryu_embed_set_paused(int paused);

const char* ryu_embed_last_error(void);
void ryu_embed_shutdown(void);

#ifdef __cplusplus
}
#endif
#endif
