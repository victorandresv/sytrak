// Headless check for libcemu_embed: boots a title, counts video frames and audio, dumps BMP screenshots.
// usage: embed_test <libcemu_embed.dylib> <dataDir> <userDir> <game> <seconds> <outDir>
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

typedef void (*video_cb)(const void*, int, int, int, int, void*);
static int (*p_init)(const char*, const char*, int, int);
static void (*p_set_cb)(video_cb, void*);
static int (*p_launch)(const char*);
static size_t (*p_read)(int16_t*, size_t);
static const char* (*p_err)(void);
static void (*p_shutdown)(void);
static void (*p_input)(uint32_t, float, float, float, float);
static void (*p_pad)(int);
static void (*p_pause)(int);
static void (*p_touch)(int, float, float);

static atomic_long g_frames, g_audioFrames, g_underruns;
static atomic_int g_peak, g_dumpRequested, g_padDump, g_w, g_h, g_padFrames;
static atomic_bool g_run = 1;
static const char* g_outDir;

static void write_bmp(const char* name, const uint8_t* bgra, int w, int h, int stride)
{
	char path[1024];
	snprintf(path, sizeof path, "%s/%s", g_outDir, name);
	FILE* f = fopen(path, "wb");
	if (!f) return;
	int row = (w * 3 + 3) & ~3, size = 54 + row * h;
	uint8_t hdr[54] = {'B', 'M'};
	*(uint32_t*)(hdr + 2) = size; *(uint32_t*)(hdr + 10) = 54; *(uint32_t*)(hdr + 14) = 40;
	*(int32_t*)(hdr + 18) = w; *(int32_t*)(hdr + 22) = h; *(uint16_t*)(hdr + 26) = 1; *(uint16_t*)(hdr + 28) = 24;
	fwrite(hdr, 1, 54, f);
	uint8_t* line = calloc(1, row);
	for (int y = h - 1; y >= 0; y--) {
		for (int x = 0; x < w; x++) memcpy(line + x * 3, bgra + (size_t)y * stride + x * 4, 3);
		fwrite(line, 1, row, f);
	}
	free(line); fclose(f);
}

static void on_video(const void* px, int w, int h, int stride, int isPad, void* u)
{
	(void)u;
	if (isPad) {
		atomic_fetch_add(&g_padFrames, 1);
		int d = atomic_exchange(&g_padDump, 0);
		if (d) { char n[64]; snprintf(n, sizeof n, "pad_%d.bmp", d); write_bmp(n, px, w, h, stride); }
		return;
	}
	atomic_fetch_add(&g_frames, 1);
	g_w = w; g_h = h;
	int d = atomic_exchange(&g_dumpRequested, 0);
	if (d) { char n[64]; snprintf(n, sizeof n, "frame_%d.bmp", d); write_bmp(n, px, w, h, stride); }
}

static void* audio_thread(void* u)
{
	// drains at exactly 48 kHz against the wall clock, like an audio device would
	(void)u;
	static int16_t buf[48000 * 2];
	struct timespec t0, ts = {0, 5 * 1000 * 1000};
	clock_gettime(CLOCK_MONOTONIC, &t0);
	long consumed = 0; int started = 0;
	while (g_run) {
		struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
		double el = (now.tv_sec - t0.tv_sec) + (now.tv_nsec - t0.tv_nsec) / 1e9;
		long due = (long)(el * 48000) - consumed;
		if (due > 4800) due = 4800;
		if (due > 0) {
			size_t n = p_read(buf, (size_t)due);
			if (n) started = 1;
			if (started && (long)n < due) atomic_fetch_add(&g_underruns, 1);
			consumed += due;
			atomic_fetch_add(&g_audioFrames, (long)n);
			int pk = 0;
			for (size_t i = 0; i < n * 2; i++) { int v = abs(buf[i]); if (v > pk) pk = v; }
			if (pk > g_peak) g_peak = pk;
		}
		nanosleep(&ts, NULL);
	}
	return NULL;
}

int main(int argc, char** argv)
{
	if (argc < 7) { fprintf(stderr, "usage: %s lib dataDir userDir game seconds outDir\n", argv[0]); return 2; }
	void* lib = dlopen(argv[1], RTLD_NOW);
	if (!lib) { fprintf(stderr, "dlopen: %s\n", dlerror()); return 1; }
	p_init = dlsym(lib, "cemu_embed_init"); p_set_cb = dlsym(lib, "cemu_embed_set_video_callback");
	p_launch = dlsym(lib, "cemu_embed_launch"); p_read = dlsym(lib, "cemu_embed_read_audio");
	p_err = dlsym(lib, "cemu_embed_last_error");
	p_input = dlsym(lib, "cemu_embed_set_input"); p_pad = dlsym(lib, "cemu_embed_set_pad_enabled"); p_pause = dlsym(lib, "cemu_embed_set_paused"); p_touch = dlsym(lib, "cemu_embed_set_touch"); p_shutdown = dlsym(lib, "cemu_embed_shutdown");
	g_outDir = argv[6];
	int secs = atoi(argv[5]);
	if (p_init(argv[2], argv[3], 1280, 720)) { fprintf(stderr, "init failed: %s\n", p_err()); return 1; }
	p_set_cb(on_video, NULL);
	int scripted = getenv("TEST_INPUT") != NULL;
	if (getenv("PAD")) p_pad(1);
	pthread_t th; pthread_create(&th, NULL, audio_thread, NULL);
	struct timespec t0; clock_gettime(CLOCK_MONOTONIC, &t0);
	if (p_launch(argv[4])) { fprintf(stderr, "launch failed: %s\n", p_err()); return 1; }
	printf("launched\n"); fflush(stdout);
	long lastF = 0, lastA = 0; int shots = 0;
	for (int t = 1; t <= secs; t++) {
		sleep(1);
		if (t % 5 == 0) {
			long f = g_frames, a = g_audioFrames;
			printf("t=%3ds  pad %d  video %.1f fps (%dx%d)  audio %.0f fr/s  peak %d  underruns %ld  err='%s'\n", t, (int)g_padFrames,
				(f - lastF) / 5.0, g_w, g_h, (a - lastA) / 5.0, g_peak, (long)g_underruns, p_err());
			fflush(stdout);
			lastF = f; lastA = a; g_peak = 0;
		}
		if (t % 15 == 0) { g_dumpRequested = ++shots; if (getenv("PAD")) g_padDump = shots; }
		if (scripted) {
			if (!getenv("TOUCH") && (t == 10 || t == 14)) { p_input(1u << 0, 0, 0, 0, 0); usleep(300000); p_input(0, 0, 0, 0, 0); } // tap A
			if (getenv("TOUCH") && (t == 10 || t == 14)) { p_touch(1, 0.5f, 0.80f); usleep(300000); p_touch(0, 0, 0); } // touch the OK button
			if (t == 20 && !getenv("NOPAUSE")) { p_pause(1); usleep(500000); long a = g_frames, b = g_audioFrames; sleep(3);
				printf("paused 3s: video frames %ld, audio frames %ld (both should be ~0)\n", (long)g_frames - a, (long)g_audioFrames - b); p_pause(0); }
		}
	}
	g_run = 0; pthread_join(th, NULL);
	p_shutdown();
	printf("done, total video frames %ld\n", (long)g_frames);
	return 0;
}
