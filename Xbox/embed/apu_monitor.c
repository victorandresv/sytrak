// Replaces hw/xbox/mcpx/apu/monitor.c: the APU fills a stream that no sound device drains, and the host reads it.
// Derived from that file (GPL-2.0-or-later, see xemu).
#include "apu_int.h"
#include "xemu_embed.h"

#define BYTES_PER_MS (48000 * 4 / 1000)

static SDL_AudioStream *host_stream;

void mcpx_apu_monitor_init(MCPXAPUState *d, Error **errp)
{
    SDL_AudioSpec spec = { .freq = 48000, .format = SDL_AUDIO_S16LE, .channels = 2 };

    d->monitor.stream = SDL_CreateAudioStream(&spec, &spec);
    if (d->monitor.stream == NULL) {
        error_setg(errp, "SDL_CreateAudioStream failed: %s", SDL_GetError());
        return;
    }
    // The host reads about 17 ms at a time: the APU keeps between two and four of those ahead.
    d->monitor.queued_bytes_low = 35 * BYTES_PER_MS;
    d->monitor.queued_bytes_high = 70 * BYTES_PER_MS;
    host_stream = d->monitor.stream;
}

void mcpx_apu_monitor_finalize(MCPXAPUState *d)
{
    host_stream = NULL;
    if (d->monitor.stream) {
        SDL_DestroyAudioStream(d->monitor.stream);
    }
}

void mcpx_apu_monitor_frame(MCPXAPUState *d)
{
    if ((d->ep_frame_div + 1) % 8) {
        return;
    }
    if (d->monitor.stream) {
        SDL_PutAudioStreamData(d->monitor.stream, d->monitor.frame_buf, sizeof(d->monitor.frame_buf));
    }
    memset(d->monitor.frame_buf, 0, sizeof(d->monitor.frame_buf));
}

int xemu_embed_read_audio(void *dst, int max_bytes)
{
    int read = host_stream ? SDL_GetAudioStreamData(host_stream, dst, max_bytes & ~3) : 0;
    return read > 0 ? read : 0;
}
