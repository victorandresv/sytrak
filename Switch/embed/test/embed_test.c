// Headless test of libswitch_embed: runs a game, counts frames and audio, saves a few frames as BMP.
// usage: embed_test <dotnetRoot> <managedDir> <dataDir> <game> <seconds> <outDir>
// env:   TEST_INPUT=1 taps L+R and A; TOUCH=1 taps the screen; NOPAUSE=1 skips the pause check.
#include "../switch_embed.h"

#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// Ryubing writes to stdout with its own file offset, so the results go to stderr: redirect the two to different files.
#define say(...) fprintf(stderr, __VA_ARGS__)

static atomic_long g_frames, g_audio_bytes, g_peak;
static atomic_int g_width, g_height, g_want_dump;
static const char* g_out;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void write_bmp(const char* path, const unsigned char* bgra, int w, int h, int stride) {
    FILE* f = fopen(path, "wb");
    if (!f) return;
    unsigned size = 54 + w * h * 4;
    unsigned char head[54] = { 'B', 'M' };
    memcpy(head + 2, &size, 4);
    unsigned off = 54, dib = 40, planes_bpp = 1 | (32 << 16);
    int nh = -h; // top-down
    memcpy(head + 10, &off, 4); memcpy(head + 14, &dib, 4);
    memcpy(head + 18, &w, 4); memcpy(head + 22, &nh, 4); memcpy(head + 26, &planes_bpp, 4);
    fwrite(head, 1, 54, f);
    for (int y = 0; y < h; y++) fwrite(bgra + (size_t)y * stride, 1, (size_t)w * 4, f);
    fclose(f);
}

static void on_video(const void* pixels, int w, int h, int stride, void* user) {
    (void)user;
    atomic_fetch_add(&g_frames, 1);
    atomic_store(&g_width, w);
    atomic_store(&g_height, h);

    int dump = atomic_exchange(&g_want_dump, 0);
    if (dump) {
        char path[1024];
        snprintf(path, sizeof path, "%s/frame_%d.bmp", g_out, dump);
        write_bmp(path, pixels, w, h, stride);
    }
}

static void* audio_thread(void* arg) {
    (void)arg;
    static unsigned char buf[4096];
    for (;;) {
        int n = ryu_embed_read_audio(buf, sizeof buf);
        if (n <= 0) { usleep(4000); continue; }
        atomic_fetch_add(&g_audio_bytes, n);
        for (int i = 0; i + 1 < n; i += 2) {
            int s = abs(*(short*)(buf + i));
            if (s > g_peak) g_peak = s;
        }
    }
    return NULL;
}

int main(int argc, char** argv) {
    if (argc < 7) { fprintf(stderr, "usage: %s dotnetRoot managedDir dataDir game seconds outDir\n", argv[0]); return 2; }
    g_out = argv[6];
    int seconds = atoi(argv[5]);

    if (ryu_embed_init(argv[1], argv[2], argv[3])) { fprintf(stderr, "init failed: %s\n", ryu_embed_last_error()); return 1; }
    ryu_embed_set_video_callback(on_video, NULL);

    double t0 = now();
    if (ryu_embed_launch(argv[4], 1920, 1080)) { fprintf(stderr, "launch failed: %s\n", ryu_embed_last_error()); return 1; }
    say("loaded in %.1f s\n", now() - t0);

    pthread_t th;
    pthread_create(&th, NULL, audio_thread, NULL);

    long last_frames = 0, last_audio = 0;
    int dumped = 0;
    for (int t = 1; t <= seconds; t++) {
        sleep(1);

        if (getenv("TEST_INPUT")) {
            // L+R starts the game from its title screen, A accepts the highlighted choice.
            if (t % 8 == 0) ryu_embed_set_input(RYU_BTN_L | RYU_BTN_R, 0, 0, 0, 0);
            else if (t % 8 == 4) ryu_embed_set_input(RYU_BTN_A, 0, 0, 0, 0);
            else ryu_embed_set_input(0, 0, 0, 0, 0);
        }
        if (getenv("TOUCH")) {
            if (t % 8 == 6) ryu_embed_set_touch(1, 0.5f, 0.8f);
            else if (t % 8 == 7) ryu_embed_set_touch(0, 0.5f, 0.8f);
        }
        if (!getenv("NOPAUSE") && t == seconds - 8) {
            long f = g_frames, a = g_audio_bytes;
            ryu_embed_set_paused(1);
            sleep(3);
            say("paused 3s: video frames %ld, audio bytes %ld (both should be ~0)\n", (long)g_frames - f, (long)g_audio_bytes - a);
            ryu_embed_set_paused(0);
            t += 3;
        }

        if (t % 5 == 0 || t == seconds) {
            long f = g_frames, a = g_audio_bytes;
            int rate = 0, ch = 0, bps = 0;
            ryu_embed_audio_format(&rate, &ch, &bps);
            say("t=%3ds  video %.1f fps (%dx%d)  audio %ld B/s (%d Hz, %d ch, %d B/sample)  peak %ld\n",
                   t, (f - last_frames) / 5.0, (int)g_width, (int)g_height, (a - last_audio) / 5, rate, ch, bps, (long)g_peak);
            last_frames = f; last_audio = a;
        }
        if (t % 15 == 0 && dumped < 6) atomic_store(&g_want_dump, ++dumped);
    }

    say("done, total video frames %ld\n", (long)g_frames);
    ryu_embed_shutdown();
    return 0;
}
