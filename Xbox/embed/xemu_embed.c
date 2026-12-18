// Takes the place of xemu's ui/xemu.c (the window and main loop). Parts follow that file (MIT/GPL, see xemu).
#include "qemu/osdep.h"
#include "qemu/module.h"
#include "qemu/thread.h"
#include "qemu/main-loop.h"
#include "qemu/rcu.h"
#include "qapi/error.h"
#include "qapi/qapi-commands-block.h"
#include "ui/console.h"
#include "system/runstate.h"
#include "system/system.h"
#include "ui/xemu-input.h"
#include "ui/xemu-settings.h"
#include "hw/xbox/smbus.h"
#include "hw/xbox/nv2a/nv2a.h"
#include "hw/xbox/nv2a/debug.h"
#include "hw/xbox/nv2a/pgraph/thirdparty/gloffscreen/gloffscreen.h"
#include <SDL3/SDL.h>
#include <epoxy/gl.h>

#include "xemu_embed.h"

QEMU_BUILD_BUG_ON(XEMU_PAD_GUIDE != CONTROLLER_BUTTON_GUIDE);
QEMU_BUILD_BUG_ON(XEMU_PAD_START != CONTROLLER_BUTTON_START);

void tcg_register_init_ctx(void);

#define FRAME_NS (NANOSECONDS_PER_SECOND / 60)

static char error_text[512];
static char *data_dir;
static xemu_embed_video_cb video_cb;
static void *video_user;
static QemuThread engine_thread, qemu_thread;
static QemuSemaphore started_sem, display_sem, shutdown_sem;
static bool running, quit_requested, qemu_exited, want_paused;
static DisplayChangeListener listener;
static DisplaySurface *vga_surface; // guarded by the main loop lock
static QEMUTimer *vblank_timer;
static ControllerState pad;
static uint32_t *frame;
static size_t frame_pixels;

// ---- what xemu's other files expect from ui/xemu.c ----

void xemu_main_loop_lock(void)
{
    qemu_mutex_lock_main_loop();
    bql_lock();
}

void xemu_main_loop_unlock(void)
{
    bql_unlock();
    qemu_mutex_unlock_main_loop();
}

SDL_Window *xemu_get_window(void) { return NULL; }
void xemu_toggle_fullscreen(void) { }
int xemu_is_fullscreen(void) { return 0; }

void xemu_eject_disc(Error **errp)
{
    Error *error = NULL;

    xbox_smc_eject_button();
    xemu_settings_set_string(&g_config.sys.files.dvd_path, "");
    qmp_eject("ide0-cd1", NULL, true, false, &error);
    if (error) {
        error_propagate(errp, error);
    }
    xbox_smc_update_tray_state();
}

void xemu_load_disc(const char *path, Error **errp)
{
    Error *error = NULL;

    xbox_smc_eject_button();
    xemu_settings_set_string(&g_config.sys.files.dvd_path, "");
    qmp_blockdev_change_medium("ide0-cd1", NULL, path, "raw", false, false, false, 0, &error);
    if (error) {
        error_propagate(errp, error);
    } else {
        xemu_settings_set_string(&g_config.sys.files.dvd_path, path);
    }
    xbox_smc_update_tray_state();
}

// xemu-settings.cc is built with SDL_GetPrefPath renamed to this, so that nothing touches the data of an
// xemu app the user may also have.
char *xemu_embed_pref_path(const char *org, const char *app)
{
    return strdup(data_dir);
}

// ---- display: no window, only the surface the VGA path draws on ----

static void gfx_switch(DisplayChangeListener *dcl, DisplaySurface *surface)
{
    vga_surface = surface;
}

static bool check_format(DisplayChangeListener *dcl, pixman_format_code_t format)
{
    return format == PIXMAN_x8r8g8b8 || format == PIXMAN_a8r8g8b8;
}

static const DisplayChangeListenerOps listener_ops = {
    .dpy_name             = "openemu",
    .dpy_gfx_switch       = gfx_switch,
    .dpy_gfx_check_format = check_format,
};

static void vblank(void *opaque)
{
    graphic_hw_update(listener.con);
    timer_mod_ns(vblank_timer, qemu_clock_get_ns(QEMU_CLOCK_REALTIME) + FRAME_NS);
}

static void display_early_init(DisplayOptions *o)
{
    display_opengl = 1;
}

static void display_init(DisplayState *ds, DisplayOptions *o)
{
    listener.ops = &listener_ops;
    listener.con = qemu_console_lookup_by_index(0);
    register_displaychangelistener(&listener);
    vblank_timer = timer_new_ns(QEMU_CLOCK_REALTIME, vblank, NULL);
    timer_mod_ns(vblank_timer, qemu_clock_get_ns(QEMU_CLOCK_REALTIME) + FRAME_NS);
    qemu_sem_post(&display_sem);
}

static QemuDisplay embed_display = {
    .type       = DISPLAY_TYPE_XEMU,
    .early_init = display_early_init,
    .init       = display_init,
};

static void register_embed_display(void)
{
    qemu_display_register(&embed_display);
}

type_init(register_embed_display);

// ---- threads ----

static void *run_qemu(void *opaque)
{
    // The sound the host plays comes from the APU (apu_monitor.c); the machine's other audio device gets
    // none, so that QEMU opens no sound device of its own.
    static char *argv[] = { (char *)"xemu", (char *)"-audio", (char *)"none", NULL };

    qemu_init(3, argv);
    int status = qemu_main_loop();
    qatomic_set(&qemu_exited, true);
    bql_unlock();
    qemu_mutex_unlock_main_loop();

    qemu_sem_wait(&shutdown_sem);
    bql_lock();
    qemu_cleanup(status);
    bql_unlock();
    return NULL;
}

static uint32_t *frame_buffer(size_t pixels)
{
    if (pixels > frame_pixels) {
        frame = g_realloc(frame, pixels * 4);
        frame_pixels = pixels;
    }
    return frame;
}

static void present(void)
{
    int texture = nv2a_get_framebuffer_surface();
    int width = 0, height = 0;

    if (texture) {
        glBindTexture(GL_TEXTURE_2D, texture);
        glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_WIDTH, &width);
        glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_HEIGHT, &height);
        uint32_t *pixels = width > 0 && height > 0 ? frame_buffer((size_t)width * height) : NULL;
        if (pixels) {
            glGetTexImage(GL_TEXTURE_2D, 0, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, pixels);
        }
        nv2a_release_framebuffer_surface();
        if (pixels && video_cb) {
            video_cb(pixels, width, height, 1, video_user);
        }
        return;
    }

    // Nothing drawn with the 3D hardware yet: show what the VGA side has.
    xemu_main_loop_lock();
    if (vga_surface && surface_bits_per_pixel(vga_surface) == 32) {
        width = surface_width(vga_surface);
        height = surface_height(vga_surface);
        uint32_t *pixels = frame_buffer((size_t)width * height);
        for (int y = 0; y < height; y++) {
            memcpy(pixels + (size_t)y * width,
                   (const uint8_t *)surface_data(vga_surface) + (size_t)y * surface_stride(vga_surface),
                   (size_t)width * 4);
        }
    }
    xemu_main_loop_unlock();
    if (width && video_cb) {
        video_cb(frame, width, height, 0, video_user);
    }
}

// XEMU_EMBED_STATS=1: once a second, print what the game managed to draw.
static void print_stats(int64_t present_ns)
{
    static unsigned int last_frames, shaders;
    static int64_t since, presented, worst_present;
    static int worst_frame;
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_REALTIME);
    static unsigned int seen;

    presented += present_ns;
    worst_present = MAX(worst_present, present_ns);
    for (; seen != g_nv2a_stats.frame_ptr; seen = (seen + 1) % NV2A_PROF_NUM_FRAMES) {
        worst_frame = MAX(worst_frame, g_nv2a_stats.frame_history[seen].mspf);
        shaders += g_nv2a_stats.frame_history[seen].counters[NV2A_PROF_SHADER_GEN];
    }
    if (now - since >= NANOSECONDS_PER_SECOND) {
        fprintf(stderr, "STATS game_fps=%u worst_frame_ms=%d new_shaders=%u copy_ms=%.1f worst_copy_ms=%.1f\n",
                g_nv2a_stats.frame_count - last_frames, worst_frame, shaders,
                presented / 60e6, worst_present / 1e6);
        last_frames = g_nv2a_stats.frame_count;
        since = now;
        presented = worst_present = 0;
        worst_frame = shaders = 0;
    }
}

// The role of xemu's main thread.
static void *run_engine(void *opaque)
{
    bool paused = false;
    bool stats = getenv("XEMU_EMBED_STATS") != NULL;

    rcu_register_thread();
    GloContext *gl = glo_context_create();
    nv2a_context_init();
    glo_set_current(NULL);

    qemu_thread_create(&qemu_thread, "qemu_main", run_qemu, NULL, QEMU_THREAD_JOINABLE);
    qemu_sem_wait(&display_sem);
    tcg_register_init_ctx();
    qemu_set_current_aio_context(qemu_get_aio_context());

    // One controller in the first port; its state is written by xemu_embed_set_pad.
    xemu_main_loop_lock();
    pad.type = (enum controller_input_device_type)2; // neither SDL kind, so nothing polls over it
    pad.name = "OpenEmu";
    pad.bound = -1;
    bound_drivers[0] = DRIVER_DUKE;
    xemu_input_bind(0, &pad, 0);
    xemu_main_loop_unlock();

    qemu_sem_post(&started_sem);
    glo_set_current(gl);
    int64_t next = qemu_clock_get_ns(QEMU_CLOCK_REALTIME);
    while (!qatomic_read(&qemu_exited)) {
        if (qatomic_read(&quit_requested)) {
            xemu_main_loop_lock();
            qemu_system_shutdown_request(SHUTDOWN_CAUSE_HOST_UI);
            xemu_main_loop_unlock();
            SDL_Delay(5);
            continue;
        }
        if (qatomic_read(&want_paused) != paused) {
            paused = !paused;
            xemu_main_loop_lock();
            if (paused) {
                vm_stop(RUN_STATE_PAUSED);
            } else {
                vm_start();
            }
            xemu_main_loop_unlock();
        }
        if (!paused) {
            int64_t start = qemu_clock_get_ns(QEMU_CLOCK_REALTIME);
            present();
            if (stats) {
                print_stats(qemu_clock_get_ns(QEMU_CLOCK_REALTIME) - start);
            }
        }
        next += FRAME_NS;
        int64_t now = qemu_clock_get_ns(QEMU_CLOCK_REALTIME);
        if (now < next) {
            SDL_DelayPrecise(next - now);
        } else {
            next = now;
        }
    }
    qemu_sem_post(&shutdown_sem);
    qemu_thread_join(&qemu_thread);
    glo_context_destroy(gl);
    rcu_unregister_thread();
    return NULL;
}

// ---- API ----

const char *xemu_embed_error(void)
{
    return error_text;
}

static int64_t file_size(const char *path)
{
    struct stat st;
    return path && *path && stat(path, &st) == 0 ? (int64_t)st.st_size : -1;
}

static int fail(const char *what, const char *path)
{
    snprintf(error_text, sizeof(error_text), "%s: %s", what, path && *path ? path : "(none)");
    return -1;
}

int xemu_embed_start(const xemu_embed_files *files)
{
    static bool used;

    if (used) {
        return fail("xemu can only start once per process", "");
    }
    if (file_size(files->flashrom) < 256 * 1024) {
        return fail("BIOS not found or too small", files->flashrom);
    }
    if (files->bootrom && *files->bootrom && file_size(files->bootrom) != 512) {
        return fail("the MCPX boot ROM must be 512 bytes", files->bootrom);
    }
    if (files->hdd && *files->hdd && file_size(files->hdd) <= 0) {
        return fail("hard disk image not found", files->hdd);
    }
    if (files->dvd && *files->dvd && file_size(files->dvd) <= 0) {
        return fail("game image not found", files->dvd);
    }
    used = true;

    data_dir = g_strdup(files->data_dir);
    g_autofree char *config = g_strdup_printf("%sxemu.toml", data_dir);
    g_autofree char *eeprom = g_strdup_printf("%seeprom.bin", data_dir);
    xemu_settings_set_path(config);
    if (!xemu_settings_load()) {
        return fail("could not read the xemu settings", xemu_settings_get_error_message());
    }
    xemu_settings_set_string(&g_config.sys.files.bootrom_path, files->bootrom ? files->bootrom : "");
    xemu_settings_set_string(&g_config.sys.files.flashrom_path, files->flashrom);
    xemu_settings_set_string(&g_config.sys.files.hdd_path, files->hdd ? files->hdd : "");
    xemu_settings_set_string(&g_config.sys.files.dvd_path, files->dvd ? files->dvd : "");
    xemu_settings_set_string(&g_config.sys.files.eeprom_path, eeprom);
    g_config.general.show_welcome = false;
    g_config.general.updates.check = false;
    g_config.display.renderer = CONFIG_DISPLAY_RENDERER_OPENGL;

    qemu_sem_init(&started_sem, 0);
    qemu_sem_init(&display_sem, 0);
    qemu_sem_init(&shutdown_sem, 0);
    qemu_thread_create(&engine_thread, "xemu-engine", run_engine, NULL, QEMU_THREAD_JOINABLE);
    qemu_sem_wait(&started_sem);
    running = true;
    return 0;
}

void xemu_embed_set_video_callback(xemu_embed_video_cb cb, void *user)
{
    video_user = user;
    video_cb = cb;
}

void xemu_embed_set_pad(uint16_t buttons, const int16_t axes[6])
{
    pad.buttons = buttons;
    memcpy(pad.axis, axes, sizeof(pad.axis));
}

void xemu_embed_set_paused(int paused)
{
    qatomic_set(&want_paused, paused != 0);
}

void xemu_embed_reset(void)
{
    if (running) {
        qemu_system_reset_request(SHUTDOWN_CAUSE_GUEST_RESET); // as xemu's own reset does
    }
}

void xemu_embed_stop(void)
{
    if (!running) {
        return;
    }
    running = false;
    qatomic_set(&quit_requested, true);
    qemu_thread_join(&engine_thread);
}
