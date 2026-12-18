// Hosts the .NET runtime and forwards to Ryujinx.Embed.dll. See switch_embed.h.
#include "switch_embed.h"

#include <dirent.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// The hostfxr / nethost API (dotnet/runtime, docs/design/features/native-hosting.md).
struct hostfxr_initialize_parameters { size_t size; const char* host_path; const char* dotnet_root; };
typedef int (*hostfxr_initialize_fn)(const char*, const struct hostfxr_initialize_parameters*, void**);
typedef int (*hostfxr_get_delegate_fn)(void*, int, void**);
typedef int (*hostfxr_close_fn)(void*);
typedef int (*load_assembly_fn)(const char*, const char*, const char*, const char*, void*, void**);
enum { HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER = 5 };
#define UNMANAGEDCALLERSONLY_METHOD ((const char*)-1)

static struct {
    int (*init)(const char*);
    void (*set_video_callback)(void*, void*);
    int (*launch)(const char*, int, int);
    int (*read_audio)(void*, int);
    void (*audio_format)(int*, int*, int*);
    void (*set_input)(uint32_t, float, float, float, float);
    void (*set_touch)(int, float, float);
    void (*set_paused)(int);
    const char* (*last_error)(void);
    void (*shutdown)(void);
} g;

static char g_error[1024] = "";

static int fail(const char* message, int code) {
    snprintf(g_error, sizeof g_error, "%s (0x%x)", message, (unsigned)code);
    return -1;
}

// The newest folder under <root>/host/fxr.
static int find_hostfxr(const char* root, char* out, size_t size) {
    char dir[1024];
    snprintf(dir, sizeof dir, "%s/host/fxr", root);
    DIR* d = opendir(dir);
    if (!d) return -1;

    char best[256] = "";
    for (struct dirent* e; (e = readdir(d));)
        if (e->d_name[0] != '.' && strcmp(e->d_name, best) > 0)
            snprintf(best, sizeof best, "%s", e->d_name);
    closedir(d);

    if (!best[0]) return -1;
    snprintf(out, size, "%s/%s/libhostfxr.dylib", dir, best);
    return 0;
}

int ryu_embed_init(const char* dotnetRoot, const char* managedDir, const char* dataDir) {
    char fxr[1536], config[1536], assembly[1536];
    if (find_hostfxr(dotnetRoot, fxr, sizeof fxr)) return fail("hostfxr not found under the .NET root", 0);

    void* lib = dlopen(fxr, RTLD_LAZY | RTLD_LOCAL);
    if (!lib) return fail(dlerror(), 0);

    hostfxr_initialize_fn initialize = dlsym(lib, "hostfxr_initialize_for_runtime_config");
    hostfxr_get_delegate_fn get_delegate = dlsym(lib, "hostfxr_get_runtime_delegate");
    hostfxr_close_fn close_host = dlsym(lib, "hostfxr_close");
    if (!initialize || !get_delegate || !close_host) return fail("hostfxr is missing entry points", 0);

    snprintf(config, sizeof config, "%s/Ryujinx.Embed.runtimeconfig.json", managedDir);
    snprintf(assembly, sizeof assembly, "%s/Ryujinx.Embed.dll", managedDir);

    struct hostfxr_initialize_parameters params = { sizeof params, NULL, dotnetRoot };
    void* host = NULL;
    int rc = initialize(config, &params, &host);
    if (rc > 1 || !host) return fail("hostfxr_initialize_for_runtime_config failed", rc);

    load_assembly_fn load = NULL;
    rc = get_delegate(host, HDT_LOAD_ASSEMBLY_AND_GET_FUNCTION_POINTER, (void**)&load);
    close_host(host);
    if (rc || !load) return fail("could not get the assembly loader", rc);

    static const struct { const char* name; void** slot; } methods[] = {
        { "Init", (void**)&g.init }, { "SetVideoCallback", (void**)&g.set_video_callback },
        { "Launch", (void**)&g.launch }, { "ReadAudio", (void**)&g.read_audio },
        { "AudioFormat", (void**)&g.audio_format }, { "SetInput", (void**)&g.set_input },
        { "SetTouch", (void**)&g.set_touch }, { "SetPaused", (void**)&g.set_paused },
        { "LastError", (void**)&g.last_error }, { "Shutdown", (void**)&g.shutdown },
    };
    for (size_t i = 0; i < sizeof methods / sizeof *methods; i++) {
        rc = load(assembly, "Ryujinx.Embed.Exports, Ryujinx.Embed", methods[i].name, UNMANAGEDCALLERSONLY_METHOD, NULL, methods[i].slot);
        if (rc || !*methods[i].slot) {
            snprintf(g_error, sizeof g_error, "could not find Ryujinx.Embed.Exports.%s (0x%x)", methods[i].name, (unsigned)rc);
            return -1;
        }
    }

    return g.init(dataDir);
}

void ryu_embed_set_video_callback(ryu_video_cb callback, void* user) { g.set_video_callback((void*)callback, user); }
int ryu_embed_launch(const char* gamePath, int width, int height) { return g.launch(gamePath, width, height); }
int ryu_embed_read_audio(void* dst, int maxBytes) { return g.read_audio ? g.read_audio(dst, maxBytes) : 0; }
void ryu_embed_audio_format(int* rate, int* channels, int* bytes) { g.audio_format(rate, channels, bytes); }
void ryu_embed_set_input(uint32_t buttons, float lx, float ly, float rx, float ry) { if (g.set_input) g.set_input(buttons, lx, ly, rx, ry); }
void ryu_embed_set_touch(int down, float x, float y) { if (g.set_touch) g.set_touch(down, x, y); }
void ryu_embed_set_paused(int paused) { if (g.set_paused) g.set_paused(paused); }
void ryu_embed_shutdown(void) { if (g.shutdown) g.shutdown(); }

const char* ryu_embed_last_error(void) {
    const char* managed = g.last_error ? g.last_error() : NULL;
    return managed ? managed : g_error;
}
