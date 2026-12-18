// Runs the engine for a few seconds and reports what came out.
// embed_test <data dir/> <bios> [mcpx] [hdd] [dvd] [seconds]; "-" leaves a file out.
// EMBED_TEST_RESET=1 presses reset a third of the way in; =paused does it as OpenEmu does, while paused.
// It presses A every two seconds unless EMBED_TEST_NO_INPUT=1.
// MallocScribble=1 makes reads of freed memory fail loudly.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <dlfcn.h>
#include <pthread.h>
#include "xemu_embed.h"

// The app loads the core, and with it the engine, from a thread that later ends: do the same.
static void *engine;
static void *load_engine(void *unused)
{
    engine = dlopen("@rpath/libxemu.dylib", RTLD_NOW);
    return NULL;
}
#define ENGINE(name) ((__typeof__(&name))dlsym(engine, #name))

static long frames, lit_frames;
static int last_width, last_height, last_bottom_up;
static unsigned int *last;
static const char *out_dir;
static void save_picture(const char *name);

static void video(const void *pixels, int width, int height, int bottom_up, void *user)
{
    const unsigned int *p = pixels;
    frames++;
    last_width = width;
    last_height = height;
    last_bottom_up = bottom_up;
    last = realloc(last, (size_t)width * height * 4);
    memcpy(last, pixels, (size_t)width * height * 4);
    for (long i = 0; i < (long)width * height; i += 97) {
        if (p[i] & 0x00ffffff) {
            lit_frames++;
            break;
        }
    }
    if (frames % 120 == 1) { // a picture every two seconds, to look at afterwards
        char name[32];
        snprintf(name, sizeof(name), "f%04ld.bmp", frames);
        save_picture(name);
    }
}

// The last picture as a 32 bit BMP, whose rows go bottom-up (positive height) or top-down (negative).
static void save_picture(const char *name)
{
    char path[1024];
    snprintf(path, sizeof(path), "%s%s", out_dir, name);
    FILE *f = last ? fopen(path, "wb") : NULL;
    if (!f) return;
    int bytes = last_width * last_height * 4, header[13] = { 54 + bytes, 0, 54, 40, last_width,
        last_bottom_up ? last_height : -last_height, 1 | 32 << 16, 0, bytes, 2835, 2835, 0, 0 };
    fwrite("BM", 1, 2, f);
    fwrite(header, 1, sizeof(header), f);
    fwrite(last, 1, bytes, f);
    fclose(f);
}

static const char *arg(int argc, char **argv, int i)
{
    return i < argc && strcmp(argv[i], "-") != 0 ? argv[i] : "";
}

int main(int argc, char **argv)
{
    if (argc < 3) {
        fprintf(stderr, "usage: %s <data dir/> <bios> [mcpx] [hdd] [dvd] [seconds]\n", argv[0]);
        return 2;
    }
    xemu_embed_files files = { .data_dir = argv[1], .flashrom = argv[2], .bootrom = arg(argc, argv, 3),
                               .hdd = arg(argc, argv, 4), .dvd = arg(argc, argv, 5) };
    int seconds = argc > 6 ? atoi(argv[6]) : 10;

    out_dir = argv[1];
    pthread_t loader;
    pthread_create(&loader, NULL, load_engine, NULL);
    pthread_join(loader, NULL);
    if (!engine) {
        fprintf(stderr, "RESULT could not load: %s\n", dlerror());
        return 1;
    }
    ENGINE(xemu_embed_set_video_callback)(video, NULL);
    if (ENGINE(xemu_embed_start)(&files) != 0) {
        fprintf(stderr, "RESULT start failed: %s\n", ENGINE(xemu_embed_error)());
        return 1;
    }
    long audio_bytes = 0, frames_when_paused = 0, loud = 0;
    static char sound[16384];
    const short rest[6] = { 0 };
    for (int tick = 0; tick < seconds * 60; tick++) {
        ENGINE(xemu_embed_set_pad)(tick % 120 < 10 && !getenv("EMBED_TEST_NO_INPUT") ? XEMU_PAD_A : 0, rest);
        int got = ENGINE(xemu_embed_read_audio)(sound, 3200);
        audio_bytes += got;
        for (int i = 1; i < got; i += 2) {
            if (sound[i] > 1 || sound[i] < -2) { // high byte of a sample: louder than a whisper
                loud++;
            }
        }
        if (tick == seconds * 30) { // pause for one second half way
            ENGINE(xemu_embed_set_paused)(1);
            usleep(200000);
            long before = frames;
            usleep(1000000);
            frames_when_paused = frames - before;
            ENGINE(xemu_embed_set_paused)(0);
        }
        if (getenv("EMBED_TEST_RESET") && tick == seconds * 20) { // the reset button, a third of the way in
            fprintf(stderr, "RESULT reset after %ld frames\n", frames);
            if (strcmp(getenv("EMBED_TEST_RESET"), "paused") == 0) { // as OpenEmu: its question pauses the game
                ENGINE(xemu_embed_set_paused)(1);
                usleep(1000000);
                ENGINE(xemu_embed_reset)();
                usleep(100000);
                ENGINE(xemu_embed_set_paused)(0);
            } else {
                ENGINE(xemu_embed_reset)();
            }
        }
        usleep(16667);
    }
    fprintf(stderr, "RESULT frames %ld (not black %ld), last %dx%d, audio %ld bytes, frames while paused %ld\n",
            frames, lit_frames, last_width, last_height, audio_bytes, frames_when_paused);
    ENGINE(xemu_embed_stop)();
    save_picture("last.bmp");
    fprintf(stderr, "RESULT audible samples %ld\n", loud);
    fprintf(stderr, "RESULT stopped\n");
    return 0;
}
