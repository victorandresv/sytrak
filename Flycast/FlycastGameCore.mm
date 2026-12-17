/*
 Copyright (c) 2026, OpenEmuCC
 All rights reserved. See FlycastGameCore.h for the license text.
 */

#import "FlycastGameCore.h"
#import <OpenEmuBase/OERingBuffer.h>

#include <OpenGL/gl3.h>
#include <dlfcn.h>
#include <stdarg.h>
#include <libretro.h>

#pragma mark - libretro entry points (resolved from flycast_libretro.dylib)

static struct {
    void *handle;
    void   (*set_environment)(retro_environment_t);
    void   (*set_video_refresh)(retro_video_refresh_t);
    void   (*set_audio_sample)(retro_audio_sample_t);
    void   (*set_audio_sample_batch)(retro_audio_sample_batch_t);
    void   (*set_input_poll)(retro_input_poll_t);
    void   (*set_input_state)(retro_input_state_t);
    void   (*init)(void);
    void   (*set_controller_port_device)(unsigned, unsigned);
    void   (*get_system_av_info)(struct retro_system_av_info *);
    bool   (*load_game)(const struct retro_game_info *);
    void   (*unload_game)(void);
    void   (*run)(void);
    void   (*reset)(void);
    size_t (*serialize_size)(void);
    bool   (*serialize)(void *, size_t);
    bool   (*unserialize)(const void *, size_t);
} lr;

static bool resolveLibretro(const char *path, const char **missing)
{
    lr.handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!lr.handle) { *missing = dlerror(); return false; }

#define RESOLVE(field, symbol) \
    if (!(*(void **)&lr.field = dlsym(lr.handle, symbol))) { *missing = symbol; return false; }
    RESOLVE(set_environment,        "retro_set_environment")
    RESOLVE(set_video_refresh,      "retro_set_video_refresh")
    RESOLVE(set_audio_sample,       "retro_set_audio_sample")
    RESOLVE(set_audio_sample_batch, "retro_set_audio_sample_batch")
    RESOLVE(set_input_poll,         "retro_set_input_poll")
    RESOLVE(set_input_state,        "retro_set_input_state")
    RESOLVE(init,                   "retro_init")
    RESOLVE(set_controller_port_device, "retro_set_controller_port_device")
    RESOLVE(get_system_av_info,     "retro_get_system_av_info")
    RESOLVE(load_game,              "retro_load_game")
    RESOLVE(unload_game,            "retro_unload_game")
    RESOLVE(run,                    "retro_run")
    RESOLVE(reset,                  "retro_reset")
    RESOLVE(serialize_size,         "retro_serialize_size")
    RESOLVE(serialize,              "retro_serialize")
    RESOLVE(unserialize,            "retro_unserialize")
#undef RESOLVE
    return true;
}

#pragma mark - Shared state (libretro callbacks are plain C functions)

#define MAX_PORTS 4

static __weak OEGameCore *gCore;
static char gSystemDir[1024];
static char gSaveDir[1024];
static struct retro_hw_render_callback gHW;
static GLint gFBO;
static unsigned gVideoW = 640, gVideoH = 480;   // size of the frame Flycast really rendered
static double gFps = 60.0, gRate = 44100.0;     // Flycast can change both at runtime
static uint32_t gButtons[MAX_PORTS];            // bit n = RETRO_DEVICE_ID_JOYPAD_n
static int16_t  gAxis[MAX_PORTS][2][2];         // [port][left/right stick][x/y]

static void log_cb(enum retro_log_level level, const char *fmt, ...)
{
    char buf[1024];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    NSLog(@"[Flycast] %s", buf);
}

static uintptr_t get_current_framebuffer(void) { return (uintptr_t)gFBO; }
static retro_proc_address_t get_proc_address(const char *sym) { return (retro_proc_address_t)dlsym(RTLD_DEFAULT, sym); }

static bool environment(unsigned cmd, void *data)
{
    switch (cmd) {
    case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
        *(const char **)data = gSystemDir;
        return true;
    case RETRO_ENVIRONMENT_GET_SAVE_DIRECTORY:
        *(const char **)data = gSaveDir;
        return true;
    case RETRO_ENVIRONMENT_GET_LOG_INTERFACE:
        ((struct retro_log_callback *)data)->log = log_cb;
        return true;
    case RETRO_ENVIRONMENT_GET_CAN_DUPE:
        *(bool *)data = true;
        return true;
    case RETRO_ENVIRONMENT_GET_PREFERRED_HW_RENDER:
        *(unsigned *)data = RETRO_HW_CONTEXT_OPENGL_CORE;
        return true;
    case RETRO_ENVIRONMENT_SET_HW_RENDER: {
        struct retro_hw_render_callback *hw = (struct retro_hw_render_callback *)data;
        hw->get_current_framebuffer = get_current_framebuffer;
        hw->get_proc_address = get_proc_address;
        gHW = *hw;
        return true;
    }
    case RETRO_ENVIRONMENT_GET_VARIABLE: {
        struct retro_variable *var = (struct retro_variable *)data;
        // OpenEmu provides a single GL context: no shared context for a render thread.
        if (!strcmp(var->key, "reicast_threaded_rendering")) { var->value = "disabled"; return true; }
        // Without a render thread one retro_run = one rendered frame: 30 fps games would run 2x unless the host follows their real rate.
        if (!strcmp(var->key, "reicast_detect_vsync_swap_interval")) { var->value = "enabled"; return true; }
        return false;   // everything else: Flycast's defaults
    }
    case RETRO_ENVIRONMENT_SET_HW_SHARED_CONTEXT:
        return false;
    case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT:
    case RETRO_ENVIRONMENT_SET_INPUT_DESCRIPTORS:
    case RETRO_ENVIRONMENT_SET_CONTROLLER_INFO:
    case RETRO_ENVIRONMENT_SET_VARIABLES:
    case RETRO_ENVIRONMENT_SET_PERFORMANCE_LEVEL:
    case RETRO_ENVIRONMENT_SET_GEOMETRY:
        return true;
    case RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO: {
        const struct retro_system_av_info *av = (const struct retro_system_av_info *)data;
        if (av->timing.fps > 0)         gFps  = av->timing.fps;
        if (av->timing.sample_rate > 0) gRate = av->timing.sample_rate;
        return true;
    }
    default:
        return false;
    }
}

static void video_refresh(const void *data, unsigned width, unsigned height, size_t pitch)
{
    if (width && height) { gVideoW = width; gVideoH = height; }
}
static void input_poll(void) {}

static void audio_sample(int16_t left, int16_t right)
{
    int16_t frame[2] = { left, right };
    [[gCore audioBufferAtIndex:0] write:frame maxLength:sizeof(frame)];
}

static size_t audio_sample_batch(const int16_t *data, size_t frames)
{
    [[gCore audioBufferAtIndex:0] write:data maxLength:frames * 2 * sizeof(int16_t)];
    return frames;
}

static int16_t input_state(unsigned port, unsigned device, unsigned index, unsigned id)
{
    if (port >= MAX_PORTS)
        return 0;
    if (device == RETRO_DEVICE_JOYPAD)
        return (id < 32) ? (gButtons[port] >> id) & 1 : 0;
    if (device == RETRO_DEVICE_ANALOG) {
        if (index == RETRO_DEVICE_INDEX_ANALOG_BUTTON)      // analog triggers: only digital here
            return ((id < 32) && ((gButtons[port] >> id) & 1)) ? 0x7FFF : 0;
        if (index <= RETRO_DEVICE_INDEX_ANALOG_RIGHT && id <= RETRO_DEVICE_ID_ANALOG_Y)
            return gAxis[port][index][id];
    }
    return 0;
}

#pragma mark - Core

@interface FlycastGameCore () <OEDCSystemResponderClient>
@end

@implementation FlycastGameCore
{
    OEIntSize _bufferSize;
    BOOL _contextReady;
    NSString *_pendingStatePath;
}

- (instancetype)init
{
    if ((self = [super init])) {
        gCore = self;
        _bufferSize = OEIntSizeMake(640, 480);
    }
    return self;
}

- (BOOL)loadFileAtPath:(NSString *)path error:(NSError **)error
{
    NSString *dylib = [[[NSBundle bundleForClass:[self class]] privateFrameworksPath] stringByAppendingPathComponent:@"flycast_libretro.dylib"];
    const char *problem = NULL;
    if (!resolveLibretro(dylib.fileSystemRepresentation, &problem)) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"Flycast could not be loaded.",
                NSLocalizedRecoverySuggestionErrorKey: [NSString stringWithFormat:@"%s", problem] }];
        return NO;
    }

    // Flycast looks for its BIOS in <system dir>/dc/ and falls back to its built-in HLE BIOS if absent.
    NSString *biosDir = self.biosDirectoryPath;
    [[NSFileManager defaultManager] createDirectoryAtPath:[biosDir stringByAppendingPathComponent:@"dc"] withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSFileManager defaultManager] createDirectoryAtPath:self.batterySavesDirectoryPath withIntermediateDirectories:YES attributes:nil error:nil];
    strlcpy(gSystemDir, biosDir.fileSystemRepresentation, sizeof(gSystemDir));
    strlcpy(gSaveDir, self.batterySavesDirectoryPath.fileSystemRepresentation, sizeof(gSaveDir));

    lr.set_environment(environment);
    lr.set_video_refresh(video_refresh);
    lr.set_audio_sample(audio_sample);
    lr.set_audio_sample_batch(audio_sample_batch);
    lr.set_input_poll(input_poll);
    lr.set_input_state(input_state);
    lr.init();

    struct retro_game_info game = { path.fileSystemRepresentation, NULL, 0, NULL };
    if (!lr.load_game(&game)) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"Flycast could not load this disc image." }];
        return NO;
    }

    // Flycast only creates the Maple controllers (and their VMUs) when the host assigns each port.
    for (unsigned port = 0; port < MAX_PORTS; port++)
        lr.set_controller_port_device(port, RETRO_DEVICE_JOYPAD);

    struct retro_system_av_info av = {};
    lr.get_system_av_info(&av);
    if (av.timing.fps > 0)         gFps  = av.timing.fps;
    if (av.timing.sample_rate > 0) gRate = av.timing.sample_rate;
    // The FBO must match the frame Flycast renders (max_width/height is a larger, square worst case).
    if (av.geometry.base_width > 0 && av.geometry.base_height > 0)
        _bufferSize = OEIntSizeMake(av.geometry.base_width, av.geometry.base_height);

    return YES;
}

- (void)executeFrame
{
    [self.renderDelegate presentDoubleBufferedFBO];
    glGetIntegerv(GL_FRAMEBUFFER_BINDING, &gFBO);

    if (!_contextReady) {
        // The GL context only exists on the emulation thread, so this can't happen at load time.
        if (gHW.context_reset)
            gHW.context_reset();
        _contextReady = YES;

        if (_pendingStatePath) {
            NSData *state = [NSData dataWithContentsOfFile:_pendingStatePath];
            if (state)
                lr.unserialize(state.bytes, state.length);
            _pendingStatePath = nil;
        }
    }

    lr.run();

}

- (void)resetEmulation
{
    lr.reset();
}

- (void)stopEmulation
{
    if (lr.handle)
        lr.unload_game();
    [super stopEmulation];
}

#pragma mark - Video / audio

- (OEGameCoreRendering)gameCoreRendering { return OEGameCoreRenderingOpenGL3Video; }
- (BOOL)needsDoubleBufferedFBO { return YES; }
- (OEIntSize)bufferSize { return _bufferSize; }
- (OEIntSize)aspectSize { return OEIntSizeMake(4, 3); }
- (NSTimeInterval)frameInterval { return gFps; }
- (NSUInteger)channelCount { return 2; }
- (double)audioSampleRate { return gRate; }

#pragma mark - Save states

- (void)saveStateToFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    [self beginPausedExecution];
    size_t size = _contextReady ? lr.serialize_size() : 0;
    NSMutableData *state = [NSMutableData dataWithLength:size];
    NSError *error = nil;
    BOOL ok = size && lr.serialize(state.mutableBytes, size) && [state writeToFile:fileName options:NSDataWritingAtomic error:&error];
    [self endPausedExecution];
    block(ok, error);
}

- (void)loadStateFromFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    if (!_contextReady) {
        // Autoload at startup: the emulator isn't running yet, apply it on the first frame.
        _pendingStatePath = fileName;
        block(YES, nil);
        return;
    }

    [self beginPausedExecution];
    NSData *state = [NSData dataWithContentsOfFile:fileName];
    BOOL ok = state && lr.unserialize(state.bytes, state.length);
    [self endPausedExecution];
    block(ok, nil);
}

#pragma mark - Input

// OpenEmu's Dreamcast buttons -> libretro joypad ids (Flycast maps JOYPAD_B/A/Y/X to DC A/B/X/Y).
static int retroIdForButton(OEDCButton button)
{
    switch (button) {
    case OEDCButtonUp:    return RETRO_DEVICE_ID_JOYPAD_UP;
    case OEDCButtonDown:  return RETRO_DEVICE_ID_JOYPAD_DOWN;
    case OEDCButtonLeft:  return RETRO_DEVICE_ID_JOYPAD_LEFT;
    case OEDCButtonRight: return RETRO_DEVICE_ID_JOYPAD_RIGHT;
    case OEDCButtonA:     return RETRO_DEVICE_ID_JOYPAD_B;
    case OEDCButtonB:     return RETRO_DEVICE_ID_JOYPAD_A;
    case OEDCButtonX:     return RETRO_DEVICE_ID_JOYPAD_Y;
    case OEDCButtonY:     return RETRO_DEVICE_ID_JOYPAD_X;
    case OEDCButtonStart: return RETRO_DEVICE_ID_JOYPAD_START;
    case OEDCAnalogL:     return RETRO_DEVICE_ID_JOYPAD_L2;
    case OEDCAnalogR:     return RETRO_DEVICE_ID_JOYPAD_R2;
    default:              return -1;
    }
}

- (oneway void)didPushDCButton:(OEDCButton)button forPlayer:(NSUInteger)player
{
    int id_ = retroIdForButton(button);
    if (id_ >= 0 && player >= 1 && player <= MAX_PORTS)
        gButtons[player - 1] |= 1u << id_;
}

- (oneway void)didReleaseDCButton:(OEDCButton)button forPlayer:(NSUInteger)player
{
    int id_ = retroIdForButton(button);
    if (id_ >= 0 && player >= 1 && player <= MAX_PORTS)
        gButtons[player - 1] &= ~(1u << id_);
}

- (oneway void)didMoveDCJoystickDirection:(OEDCButton)button withValue:(CGFloat)value forPlayer:(NSUInteger)player
{
    if (player < 1 || player > MAX_PORTS)
        return;
    NSUInteger port = player - 1;
    int16_t v = (int16_t)(value * 32767.0);

    switch (button) {
    case OEDCAnalogUp:    gAxis[port][RETRO_DEVICE_INDEX_ANALOG_LEFT][RETRO_DEVICE_ID_ANALOG_Y] = -v; break;
    case OEDCAnalogDown:  gAxis[port][RETRO_DEVICE_INDEX_ANALOG_LEFT][RETRO_DEVICE_ID_ANALOG_Y] =  v; break;
    case OEDCAnalogLeft:  gAxis[port][RETRO_DEVICE_INDEX_ANALOG_LEFT][RETRO_DEVICE_ID_ANALOG_X] = -v; break;
    case OEDCAnalogRight: gAxis[port][RETRO_DEVICE_INDEX_ANALOG_LEFT][RETRO_DEVICE_ID_ANALOG_X] =  v; break;
    case OEDCAnalogL:     // triggers arrive as axes, Flycast reads them as buttons here
    case OEDCAnalogR: {
        int id_ = retroIdForButton(button);
        if (value > 0.0) gButtons[port] |= 1u << id_; else gButtons[port] &= ~(1u << id_);
        break;
    }
    default: break;
    }
}

@end
