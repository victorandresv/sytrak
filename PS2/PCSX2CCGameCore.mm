/*
 Copyright (c) 2026, OpenEmuCC

 Redistribution and use in source and binary forms, with or without
 modification, are permitted provided that the following conditions are met:
     * Redistributions of source code must retain the above copyright
       notice, this list of conditions and the following disclaimer.
     * Redistributions in binary form must reproduce the above copyright
       notice, this list of conditions and the following disclaimer in the
       documentation and/or other materials provided with the distribution.
     * Neither the name of the OpenEmu Team nor the
       names of its contributors may be used to endorse or promote products
       derived from this software without specific prior written permission.

 THIS SOFTWARE IS PROVIDED BY OpenEmu Team ''AS IS'' AND ANY
 EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
 WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
 DISCLAIMED. IN NO EVENT SHALL OpenEmu Team BE LIABLE FOR ANY
 DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
 (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
  LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
 ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
  SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#import "PCSX2CCGameCore.h"
#import <OpenEmuBase/OERingBuffer.h>
#include <dlfcn.h>
#include "libretro.h"

#define MAX_PORTS 2
#define VIDEO_W 4800            // OpenEmu's bitmap renderer needs a fixed buffer: frames are drawn into its top-left corner.
#define VIDEO_H 2880            // The engine's largest output canvas (MTLLibretro::kMaxCanvasWidth/Height): 6x at 4:3 or 16:9.

#pragma mark - The engine (armsx2_libretro.dylib is loaded at run time)

static struct {
    void *handle;
    void (*set_environment)(retro_environment_t);
    void (*set_video_refresh)(retro_video_refresh_t);
    void (*set_audio_sample)(retro_audio_sample_t);
    void (*set_audio_sample_batch)(retro_audio_sample_batch_t);
    void (*set_input_poll)(retro_input_poll_t);
    void (*set_input_state)(retro_input_state_t);
    void (*init)(void);
    void (*deinit)(void);
    bool (*load_game)(const struct retro_game_info *);
    void (*unload_game)(void);
    void (*run)(void);
    void (*reset)(void);
    void (*get_system_av_info)(struct retro_system_av_info *);
    size_t (*serialize_size)(void);
    bool (*serialize)(void *, size_t);
    bool (*unserialize)(const void *, size_t);
} lr;

static bool resolveEngine(const char *path, const char **problem)
{
    if (lr.handle)
        return true;
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        *problem = dlerror();
        return false;
    }
#define RESOLVE(field, name) \
    if (!(*(void **)&lr.field = dlsym(handle, name))) { *problem = name; return false; }
    RESOLVE(set_environment,        "retro_set_environment")
    RESOLVE(set_video_refresh,      "retro_set_video_refresh")
    RESOLVE(set_audio_sample,       "retro_set_audio_sample")
    RESOLVE(set_audio_sample_batch, "retro_set_audio_sample_batch")
    RESOLVE(set_input_poll,         "retro_set_input_poll")
    RESOLVE(set_input_state,        "retro_set_input_state")
    RESOLVE(init,                   "retro_init")
    RESOLVE(deinit,                 "retro_deinit")
    RESOLVE(load_game,              "retro_load_game")
    RESOLVE(unload_game,            "retro_unload_game")
    RESOLVE(run,                    "retro_run")
    RESOLVE(reset,                  "retro_reset")
    RESOLVE(get_system_av_info,     "retro_get_system_av_info")
    RESOLVE(serialize_size,         "retro_serialize_size")
    RESOLVE(serialize,              "retro_serialize")
    RESOLVE(unserialize,            "retro_unserialize")
#undef RESOLVE
    lr.handle = handle;
    return true;
}

#pragma mark - Core

@interface PCSX2CCGameCore () <OEPS2SystemResponderClient>
- (void)receiveFrame:(const uint32_t *)pixels width:(unsigned)width height:(unsigned)height pitch:(size_t)pitch;
- (size_t)receiveAudio:(const int16_t *)frames count:(size_t)count;
- (bool)handleEnvironment:(unsigned)command data:(void *)data;
- (int16_t)inputForPort:(unsigned)port device:(unsigned)device index:(unsigned)index id:(unsigned)id;
- (void)pollInput;
@end

// libretro's callbacks carry no context; there is one core per process.
static __weak PCSX2CCGameCore *gCore;

static bool environmentCallback(unsigned command, void *data) { return [gCore handleEnvironment:command data:data]; }
static void videoCallback(const void *data, unsigned width, unsigned height, size_t pitch)
{
    if (data)   // a null frame repeats the last one
        [gCore receiveFrame:(const uint32_t *)data width:width height:height pitch:pitch];
}
static size_t audioBatchCallback(const int16_t *data, size_t frames) { return [gCore receiveAudio:data count:frames]; }
static void audioSampleCallback(int16_t left, int16_t right) { const int16_t pair[2] = { left, right }; [gCore receiveAudio:pair count:1]; }
static void inputPollCallback(void) { [gCore pollInput]; }
static int16_t inputStateCallback(unsigned port, unsigned device, unsigned index, unsigned id)
{
    return [gCore inputForPort:port device:device index:index id:id];
}
static void logCallback(enum retro_log_level level, const char *format, ...)
{
    static const bool verbose = getenv("PCSX2CC_LOG") != NULL;
    if (!verbose && level < RETRO_LOG_WARN)
        return;
    va_list args;
    va_start(args, format);
    char line[1024];
    vsnprintf(line, sizeof line, format, args);
    va_end(args);
    NSLog(@"[PCSX2] %s", line);
}

@implementation PCSX2CCGameCore
{
    uint32_t *_video;                   // BGRA frame shown by OpenEmu
    OEIntRect _screenRect;              // the part of the buffer that holds the current frame
    OEIntSize _aspectSize;
    double _fps;
    NSString *_systemDirectory;         // the engine keeps its folders in <system directory>/pcsx2
    NSString *_gamePath;
    NSArray<NSMutableDictionary *> *_displayModes;
    NSUInteger _resolutionIndex;
    BOOL _optionsChanged;
    BOOL _loaded;
    NSData *_pendingState;              // a state asked for while the engine was still booting
    NSUInteger _pendingStateTries;
    NSUInteger _frameCount;

    uint32_t _buttons[MAX_PORTS];       // bit per RETRO_DEVICE_ID_JOYPAD_*
    uint32_t _tapped[MAX_PORTS];        // pressed since the engine last polled: a tap shorter than a frame still counts
    float _stick[MAX_PORTS][8];         // left stick up/down/left/right, then the right stick's
    uint32_t _polled[MAX_PORTS];
}

- (instancetype)init
{
    if ((self = [super init])) {
        _screenRect = OEIntRectMake(0, 0, 640, 480);
        _aspectSize = OEIntSizeMake(4, 3);
        _fps = 59.94;
        _video = (uint32_t *)calloc((size_t)VIDEO_W * VIDEO_H, sizeof(uint32_t));
    }
    return self;
}

- (void)dealloc
{
    free(_video);
}

#pragma mark - Loading

static NSString *const kResolutionKey = @"resolution";

- (BOOL)loadFileAtPath:(NSString *)path error:(NSError **)error
{
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    NSString *dylib = [bundle.privateFrameworksPath stringByAppendingPathComponent:@"armsx2_libretro.dylib"];
    const char *problem = NULL;
    if (!resolveEngine(dylib.fileSystemRepresentation, &problem)) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"PCSX2 could not be loaded.",
                NSLocalizedRecoverySuggestionErrorKey: [NSString stringWithFormat:@"%s", problem] }];
        return NO;
    }

    // The engine wants <system directory>/pcsx2/{bios,resources,...}. Its resources ship in the core and the BIOS
    // is OpenEmu's own BIOS folder; saves, memory cards and the shader cache live in the rest.
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *biosDirectory = self.biosDirectoryPath;
    _systemDirectory = [biosDirectory.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"PS2"];
    NSString *engineDirectory = [_systemDirectory stringByAppendingPathComponent:@"pcsx2"];
    [fileManager createDirectoryAtPath:engineDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    [fileManager createDirectoryAtPath:biosDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    [self linkItemAt:[engineDirectory stringByAppendingPathComponent:@"bios"] to:biosDirectory];
    [self linkItemAt:[engineDirectory stringByAppendingPathComponent:@"resources"]
                  to:[bundle.resourcePath stringByAppendingPathComponent:@"PCSX2/resources"]];

    if (![self hasBIOSIn:biosDirectory]) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"PlayStation 2 BIOS not found.",
                NSLocalizedRecoverySuggestionErrorKey: [NSString stringWithFormat:
                    @"Copy a PlayStation 2 BIOS image (for example scph39001.bin) into the BIOS folder:\n%@", biosDirectory] }];
        return NO;
    }

    _resolutionIndex = [self savedResolutionIndex];
    _gamePath = [path copy];
    gCore = self;

    lr.set_environment(environmentCallback);
    lr.set_video_refresh(videoCallback);
    lr.set_audio_sample(audioSampleCallback);
    lr.set_audio_sample_batch(audioBatchCallback);
    lr.set_input_poll(inputPollCallback);
    lr.set_input_state(inputStateCallback);
    lr.init();

    struct retro_game_info game = { _gamePath.fileSystemRepresentation, NULL, 0, NULL };
    if (!lr.load_game(&game)) {
        lr.deinit();
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"PCSX2 could not start this game." }];
        return NO;
    }
    struct retro_system_av_info av = {};
    lr.get_system_av_info(&av);
    if (av.timing.fps > 1.0)
        _fps = av.timing.fps;
    _loaded = YES;
    return YES;
}

- (void)linkItemAt:(NSString *)link to:(NSString *)target
{
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSDictionary *attributes = [fileManager attributesOfItemAtPath:link error:nil];
    if (attributes && ![attributes[NSFileType] isEqual:NSFileTypeSymbolicLink])
        return;     // a real folder somebody made: leave it
    [fileManager removeItemAtPath:link error:nil];
    [fileManager createSymbolicLinkAtPath:link withDestinationPath:target error:nil];
}

- (BOOL)hasBIOSIn:(NSString *)directory
{
    NSFileManager *fileManager = [NSFileManager defaultManager];
    for (NSString *name in [fileManager contentsOfDirectoryAtPath:directory error:nil]) {
        if ([name.pathExtension caseInsensitiveCompare:@"bin"] != NSOrderedSame)
            continue;
        NSDictionary *attributes = [fileManager attributesOfItemAtPath:[directory stringByAppendingPathComponent:name] error:nil];
        if (attributes.fileSize >= 4000000)     // PS2 BIOS images are 4 MB; PS1 and module files are smaller
            return YES;
    }
    return NO;
}

#pragma mark - Running

- (void)executeFrame
{
    if (_pendingState && ++_frameCount % 30 == 0) {
        // The engine accepts a state only once the game is running, which takes a few seconds after load.
        if (lr.unserialize(_pendingState.bytes, _pendingState.length) || ++_pendingStateTries > 40)
            _pendingState = nil;
    }
    lr.run();
}

- (void)resetEmulation
{
    lr.reset();
}

- (void)stopEmulation
{
    if (_loaded) {
        _loaded = NO;
        lr.unload_game();
        lr.deinit();
    }
    [super stopEmulation];
}

#pragma mark - Video / audio

- (void)receiveFrame:(const uint32_t *)pixels width:(unsigned)width height:(unsigned)height pitch:(size_t)pitch
{
    width = MIN(width, VIDEO_W);
    height = MIN(height, VIDEO_H);
    if (!width || !height)
        return;
    // The engine's frame is XRGB8888 with a zero alpha byte; make it opaque on the way in.
    for (unsigned y = 0; y < height; y++) {
        const uint32_t *source = (const uint32_t *)((const uint8_t *)pixels + y * pitch);
        uint32_t *destination = _video + (size_t)y * VIDEO_W;
        for (unsigned x = 0; x < width; x++)
            destination[x] = source[x] | 0xFF000000u;
    }
    // The canvas already has the picture's aspect ratio (4:3 or 16:9) and follows the internal resolution.
    if (width != _screenRect.size.width || height != _screenRect.size.height) {
        _screenRect = OEIntRectMake(0, 0, width, height);
        _aspectSize = OEIntSizeMake(width, height);
    }
}

- (size_t)receiveAudio:(const int16_t *)frames count:(size_t)count
{
    [[self audioBufferAtIndex:0] write:frames maxLength:count * 2 * sizeof(int16_t)];
    return count;
}

- (OEGameCoreRendering)gameCoreRendering { return OEGameCoreRenderingBitmap; }
- (const void *)getVideoBufferWithHint:(void *)hint { return _video; }
- (OEIntSize)bufferSize { return OEIntSizeMake(VIDEO_W, VIDEO_H); }
- (OEIntRect)screenRect { return _screenRect; }
- (OEIntSize)aspectSize { return _aspectSize; }
- (uint32_t)pixelFormat { return OEPixelFormat_BGRA; }
- (uint32_t)pixelType { return OEPixelType_UNSIGNED_INT_8_8_8_8_REV; }   // bytes in memory: B, G, R, A
- (NSTimeInterval)frameInterval { return _fps; }       // 50 for a PAL game, 59.94 for NTSC; read again each frame
- (NSUInteger)channelCount { return 2; }
- (double)audioSampleRate { return 48000.0; }

#pragma mark - Engine environment

- (bool)handleEnvironment:(unsigned)command data:(void *)data
{
    switch (command) {
    case RETRO_ENVIRONMENT_GET_SYSTEM_DIRECTORY:
        *(const char **)data = _systemDirectory.fileSystemRepresentation;
        return true;
    case RETRO_ENVIRONMENT_SET_PIXEL_FORMAT:
        return *(const enum retro_pixel_format *)data == RETRO_PIXEL_FORMAT_XRGB8888;
    case RETRO_ENVIRONMENT_GET_LOG_INTERFACE:
        ((struct retro_log_callback *)data)->log = logCallback;
        return true;
    case RETRO_ENVIRONMENT_GET_VARIABLE: {
        struct retro_variable *variable = (struct retro_variable *)data;
        if (!strcmp(variable->key, "armsx2_upscale")) {
            static char value[8];
            snprintf(value, sizeof value, "%lux", (unsigned long)_resolutionIndex + 1);
            variable->value = value;
            return true;
        }
        return false;       // every other option keeps the engine's default
    }
    case RETRO_ENVIRONMENT_GET_VARIABLE_UPDATE:
        *(bool *)data = _optionsChanged;
        _optionsChanged = NO;
        return true;
    case RETRO_ENVIRONMENT_SET_SYSTEM_AV_INFO: {
        const struct retro_system_av_info *av = (const struct retro_system_av_info *)data;
        if (av->timing.fps > 1.0)
            _fps = av->timing.fps;
        return true;
    }
    case RETRO_ENVIRONMENT_SET_VARIABLES:
    case RETRO_ENVIRONMENT_SET_GEOMETRY:
    case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME:
        return true;
    default:
        return false;
    }
}

#pragma mark - Display mode: internal resolution

// The engine renders at a whole multiple of the PS2's native resolution; the menu entry n is scale n + 1.
static NSArray<NSString *> *ResolutionNames(void)
{
    return @[@"Native (1x)", @"2x (~720p)", @"3x (~1080p)", @"4x (~1440p)", @"5x (~2160p)", @"6x (4K)"];
}

- (NSUInteger)savedResolutionIndex
{
    NSUInteger i = [ResolutionNames() indexOfObject:self.displayModeInfo[kResolutionKey] ?: @""];
    return i == NSNotFound ? 1 : i;     // 2x unless the user chose otherwise
}

- (NSArray<NSDictionary<NSString *, id> *> *)displayModes
{
    if (!_displayModes) {
        NSMutableArray *modes = [NSMutableArray arrayWithObject:@{ OEGameCoreDisplayModeLabelKey : @"Internal Resolution" }];
        NSUInteger saved = [self savedResolutionIndex];
        [ResolutionNames() enumerateObjectsUsingBlock:^(NSString *name, NSUInteger i, BOOL *stop) {
            [modes addObject:[@{ OEGameCoreDisplayModeNameKey : name,
                                 OEGameCoreDisplayModePrefKeyNameKey : kResolutionKey,
                                 OEGameCoreDisplayModeStateKey : @(i == saved) } mutableCopy]];
        }];
        _displayModes = modes;
    }
    return _displayModes;
}

- (void)changeDisplayWithMode:(NSString *)displayMode
{
    NSUInteger index = [ResolutionNames() indexOfObject:displayMode];
    if (index == NSNotFound)
        return;
    for (NSMutableDictionary *mode in [self displayModes])
        if (mode[OEGameCoreDisplayModeNameKey])
            mode[OEGameCoreDisplayModeStateKey] = @([mode[OEGameCoreDisplayModeNameKey] isEqual:displayMode]);
    _resolutionIndex = index;
    _optionsChanged = YES;      // the engine reads its options again at the next frame
}

#pragma mark - Save states

- (void)saveStateToFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    size_t size = _loaded ? lr.serialize_size() : 0;
    NSMutableData *state = [NSMutableData dataWithLength:size];
    NSError *error = nil;
    BOOL ok = size && lr.serialize(state.mutableBytes, size) && [state writeToFile:fileName options:NSDataWritingAtomic error:&error];
    block(ok, error);
}

- (void)loadStateFromFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    NSData *state = _loaded ? [NSData dataWithContentsOfFile:fileName] : nil;
    if (!state) {
        block(NO, nil);
    } else if (lr.unserialize(state.bytes, state.length)) {
        block(YES, nil);
    } else {
        _pendingState = state;      // the engine is still booting (autoload at startup): try again shortly
        _pendingStateTries = 0;
        block(YES, nil);
    }
}

#pragma mark - Input

static int retroButtonForPS2Button(OEPS2Button button)
{
    switch (button) {
    case OEPS2ButtonUp:       return RETRO_DEVICE_ID_JOYPAD_UP;
    case OEPS2ButtonDown:     return RETRO_DEVICE_ID_JOYPAD_DOWN;
    case OEPS2ButtonLeft:     return RETRO_DEVICE_ID_JOYPAD_LEFT;
    case OEPS2ButtonRight:    return RETRO_DEVICE_ID_JOYPAD_RIGHT;
    case OEPS2ButtonTriangle: return RETRO_DEVICE_ID_JOYPAD_X;
    case OEPS2ButtonCircle:   return RETRO_DEVICE_ID_JOYPAD_A;
    case OEPS2ButtonCross:    return RETRO_DEVICE_ID_JOYPAD_B;
    case OEPS2ButtonSquare:   return RETRO_DEVICE_ID_JOYPAD_Y;
    case OEPS2ButtonL1:       return RETRO_DEVICE_ID_JOYPAD_L;
    case OEPS2ButtonL2:       return RETRO_DEVICE_ID_JOYPAD_L2;
    case OEPS2ButtonL3:       return RETRO_DEVICE_ID_JOYPAD_L3;
    case OEPS2ButtonR1:       return RETRO_DEVICE_ID_JOYPAD_R;
    case OEPS2ButtonR2:       return RETRO_DEVICE_ID_JOYPAD_R2;
    case OEPS2ButtonR3:       return RETRO_DEVICE_ID_JOYPAD_R3;
    case OEPS2ButtonStart:    return RETRO_DEVICE_ID_JOYPAD_START;
    case OEPS2ButtonSelect:   return RETRO_DEVICE_ID_JOYPAD_SELECT;
    default:                  return -1;
    }
}

- (oneway void)didPushPS2Button:(OEPS2Button)button forPlayer:(NSUInteger)player
{
    int control = retroButtonForPS2Button(button);
    if (control < 0 || player < 1 || player > MAX_PORTS)
        return;
    _buttons[player - 1] |= 1u << control;
    _tapped[player - 1] |= 1u << control;
}

- (oneway void)didReleasePS2Button:(OEPS2Button)button forPlayer:(NSUInteger)player
{
    int control = retroButtonForPS2Button(button);
    if (control >= 0 && player >= 1 && player <= MAX_PORTS)
        _buttons[player - 1] &= ~(1u << control);
}

- (oneway void)didMovePS2JoystickDirection:(OEPS2Button)button withValue:(CGFloat)value forPlayer:(NSUInteger)player
{
    if (player < 1 || player > MAX_PORTS || button < OEPS2LeftAnalogUp || button > OEPS2RightAnalogRight)
        return;
    _stick[player - 1][button - OEPS2LeftAnalogUp] = (float)value;     // 0-3 left stick, 4-7 right stick (up, down, left, right)
}

- (void)pollInput
{
    for (int port = 0; port < MAX_PORTS; port++) {
        _polled[port] = _buttons[port] | _tapped[port];
        _tapped[port] = 0;
    }
}

- (int16_t)inputForPort:(unsigned)port device:(unsigned)device index:(unsigned)index id:(unsigned)control
{
    if (port >= MAX_PORTS)
        return 0;
    if (device == RETRO_DEVICE_JOYPAD)
        return (_polled[port] >> control) & 1;
    if (device == RETRO_DEVICE_ANALOG && index <= RETRO_DEVICE_INDEX_ANALOG_RIGHT && control <= RETRO_DEVICE_ID_ANALOG_Y) {
        const float *stick = _stick[port] + (index == RETRO_DEVICE_INDEX_ANALOG_LEFT ? 0 : 4);
        float axis = control == RETRO_DEVICE_ID_ANALOG_X ? stick[3] - stick[2] : stick[1] - stick[0];     // +Y is down in libretro
        return (int16_t)(MAX(-1.0f, MIN(1.0f, axis)) * 32767.0f);
    }
    return 0;
}

@end
