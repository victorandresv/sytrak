// Drives libopenemu_rpcs3 the way the core does and prints what comes out.
// usage: embed_test libopenemu_rpcs3.dylib data-dir game seconds [frame.ppm]
// Halfway through it presses cross.
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "../rp_embed.h"

static int s_frames, s_width, s_height, s_bgra;
static unsigned char* s_last;

static void on_video(const void* pixels, int width, int height, int pitch, int is_bgra, void* user)
{
	(void)user;
	if (!s_last || width != s_width || height != s_height)
		s_last = realloc(s_last, (size_t)width * height * 4);
	for (int y = 0; y < height; y++)
		memcpy(s_last + (size_t)y * width * 4, (const char*)pixels + (size_t)y * pitch, (size_t)width * 4);
	s_width = width;
	s_height = height;
	s_bgra = is_bgra;
	s_frames++;
}

static void print_pixel(const char* name, int y)
{
	const unsigned char* p = s_last + ((size_t)y * s_width + s_width / 2) * 4;
	printf("%s rgb %d,%d,%d  ", name, p[s_bgra ? 2 : 0], p[1], p[s_bgra ? 0 : 2]);
}

#define LOAD(name) __typeof__(name)* f_##name = (__typeof__(name)*)dlsym(lib, #name); \
	if (!f_##name) { fprintf(stderr, "missing %s\n", #name); return 1; }

int main(int argc, char** argv)
{
	if (argc < 5) { fprintf(stderr, "usage: %s dylib data-dir game seconds [ppm]\n", argv[0]); return 2; }
	setvbuf(stdout, NULL, _IONBF, 0);
	setenv("RPCS3_CONFIG_DIR", argv[2], 1);

	void* lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
	if (!lib) { fprintf(stderr, "%s\n", dlerror()); return 1; }
	LOAD(rp_start) LOAD(rp_set_pad) LOAD(rp_read_audio) LOAD(rp_set_paused) LOAD(rp_is_running) LOAD(rp_stop)

	char error[512] = "";
	if (!f_rp_start(argv[3], on_video, NULL, error, sizeof(error))) { printf("start failed: %s\n", error); _exit(1); }
	printf("launched\n");

	long audio_frames = 0;
	int peak = 0;
	// The first launch compiles for minutes, so wait for a picture, let it settle,
	// press cross and look again. argv[4] caps the whole wait, in seconds.
	const int ticks = atoi(argv[4]) * 100;
	int seen = -1;
	for (int i = 0; i < ticks; i++)
	{
		short samples[480 * 2];
		const int got = f_rp_read_audio(samples, 480);
		audio_frames += got;
		for (int s = 0; s < got * 2; s++)
			if (abs(samples[s]) > peak) peak = abs(samples[s]);
		if (seen < 0 && s_last && s_last[((size_t)s_height / 4 * s_width) * 4 + (s_bgra ? 2 : 0)] > 200)
		{
			seen = i;
			printf("picture after %d s\n", i / 100);
		}
		if (seen >= 0 && i == seen + 300)
		{
			printf("before cross: ");
			print_pixel("top", s_height / 4);
			print_pixel("bottom", s_height * 3 / 4);
			printf("frames %d\n", s_frames);
			f_rp_set_pad(0, RP_CROSS, 128, 128, 128, 128, 0, 0);
		}
		if (seen >= 0 && i > seen + 300 && i % 100 == 0)
		{
			printf("  +%d s: ", (i - seen) / 100);
			print_pixel("top", s_height / 4);
			print_pixel("bottom", s_height * 3 / 4);
			printf("frames %d\n", s_frames);
		}
		if (seen >= 0 && i == seen + 900)
			break;
		usleep(10000);
	}

	printf("video frames %d (%dx%d), audio frames %ld, peak %d\n", s_frames, s_width, s_height, audio_frames, peak);
	if (s_last)
	{
		printf("after cross:  ");
		print_pixel("top", s_height / 4);
		print_pixel("bottom", s_height * 3 / 4);
		printf("\n");
		if (argc > 5)
		{
			FILE* f = fopen(argv[5], "wb");
			fprintf(f, "P6\n%d %d\n255\n", s_width, s_height);
			for (int i = 0; i < s_width * s_height; i++)
			{
				const unsigned char* p = s_last + (size_t)i * 4;
				const unsigned char rgb[3] = {p[s_bgra ? 2 : 0], p[1], p[s_bgra ? 0 : 2]};
				fwrite(rgb, 1, 3, f);
			}
			fclose(f);
		}
	}

	f_rp_set_paused(1);
	const int paused_at = s_frames;
	usleep(500000);
	printf("frames while paused: %d\n", s_frames - paused_at);
	f_rp_set_paused(0);

	f_rp_stop();
	printf("stopped, running=%d\n", f_rp_is_running());
	_exit(0);
}
