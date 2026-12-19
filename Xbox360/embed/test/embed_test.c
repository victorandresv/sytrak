// Runs libxenia_embed.dylib the way the core does, without OpenEmu.
//   embed_test <dylib> <storage dir> <game> <seconds> [frame.ppm]
// Build: clang -I Xbox360/embed Xbox360/embed/test/embed_test.c -o embed_test
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "xe_embed.h"

static int frames, frame_w, frame_h;
static uint8_t *last;

static void video(const void *pixels, int width, int height, int stride,
                  void *user) {
  (void)user;
  if (frame_w != width || frame_h != height) {
    last = realloc(last, (size_t)width * height * 4);
    frame_w = width;
    frame_h = height;
  }
  for (int y = 0; y < height; y++)
    memcpy(last + (size_t)y * width * 4,
           (const uint8_t *)pixels + (size_t)y * stride, (size_t)width * 4);
  frames++;
}

#define LOAD(name)                                         \
  __typeof__(&name) p_##name = dlsym(lib, #name);          \
  if (!p_##name) {                                         \
    fprintf(stderr, "missing symbol %s\n", #name);         \
    return 2;                                              \
  }

int main(int argc, char **argv) {
  if (argc < 5) {
    fprintf(stderr, "usage: %s dylib storage game seconds [frame.ppm]\n", argv[0]);
    return 2;
  }
  void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  if (!lib) {
    fprintf(stderr, "%s\n", dlerror());
    return 2;
  }
  LOAD(xe_embed_init)
  LOAD(xe_embed_set_video_callback)
  LOAD(xe_embed_launch)
  LOAD(xe_embed_read_audio)
  LOAD(xe_embed_set_input)
  LOAD(xe_embed_set_paused)
  LOAD(xe_embed_last_error)
  LOAD(xe_embed_shutdown)

  if (p_xe_embed_init(argv[2])) {
    fprintf(stderr, "init: %s\n", p_xe_embed_last_error());
    return 1;
  }
  p_xe_embed_set_video_callback(video, NULL);
  if (p_xe_embed_launch(argv[3])) {
    printf("launch failed: %s\n", p_xe_embed_last_error());
  } else {
    puts("launched");
    long total_audio = 0;
    int peak = 0;
    int ticks = atoi(argv[4]) * 60;
    int16_t audio[800 * 2];
    for (int i = 0; i < ticks; i++) {
      size_t got = p_xe_embed_read_audio(audio, 800);
      total_audio += (long)got;
      for (size_t n = 0; n < got * 2; n++)
        if (abs(audio[n]) > peak) peak = abs(audio[n]);
      // press A once a second
      p_xe_embed_set_input(0, (i % 60) < 5 ? XE_BTN_A : 0, 0, 0, 0, 0, 0, 0);
      if (i == ticks / 2) {
        p_xe_embed_set_paused(1);
        usleep(200000);
        p_xe_embed_set_paused(0);
      }
      usleep(16667);
    }
    printf("video frames %d (%dx%d), audio frames %ld, peak %d\n", frames,
           frame_w, frame_h, total_audio, peak);
    if (last) {
      const uint8_t *top = last + ((size_t)(frame_h / 4) * frame_w + frame_w / 2) * 4;
      const uint8_t *low = last + ((size_t)(frame_h * 3 / 4) * frame_w + frame_w / 2) * 4;
      printf("top rgb %d,%d,%d  bottom rgb %d,%d,%d\n", top[0], top[1], top[2],
             low[0], low[1], low[2]);
    }
  }
  p_xe_embed_shutdown();
  if (argc > 5 && last) {
    FILE *f = fopen(argv[5], "wb");
    fprintf(f, "P6\n%d %d\n255\n", frame_w, frame_h);
    for (long i = 0; i < (long)frame_w * frame_h; i++) fwrite(last + i * 4, 1, 3, f);
    fclose(f);
  }
  puts("shut down");
  fflush(stdout);  // the engine leaves with _exit, which flushes nothing
  return 0;
}
