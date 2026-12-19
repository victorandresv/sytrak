#import "XeniaCCGameCore.h"
#import <OpenEmuBase/OERingBuffer.h>
#include <dlfcn.h>
#include "xe_embed.h"

#pragma mark - The engine (libxenia_embed.dylib is loaded at run time)

static struct {
    void *handle;
    int (*init)(const char *storageDir);
    void (*set_video_callback)(xe_embed_video_cb, void *);
    int (*launch)(const char *gamePath);
    size_t (*read_audio)(int16_t *dst, size_t frames);
    void (*set_input)(int player, uint16_t buttons, float leftTrigger, float rightTrigger,
                      float leftX, float leftY, float rightX, float rightY);
    void (*set_paused)(int);
    const char *(*last_error)(void);
    void (*shutdown)(void);
} xenia;

static BOOL resolveEngine(const char *path, const char **problem)
{
    if (xenia.handle)
        return YES;
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        *problem = dlerror();
        return NO;
    }
#define RESOLVE(field, name) \
    if (!(*(void **)&xenia.field = dlsym(handle, name))) { *problem = name; return NO; }
    RESOLVE(init,               "xe_embed_init")
    RESOLVE(set_video_callback, "xe_embed_set_video_callback")
    RESOLVE(launch,             "xe_embed_launch")
    RESOLVE(read_audio,         "xe_embed_read_audio")
    RESOLVE(set_input,          "xe_embed_set_input")
    RESOLVE(set_paused,         "xe_embed_set_paused")
    RESOLVE(last_error,         "xe_embed_last_error")
    RESOLVE(shutdown,           "xe_embed_shutdown")
#undef RESOLVE
    xenia.handle = handle;
    return YES;
}

#pragma mark - Core

#define MAX_WIDTH  2560
#define MAX_HEIGHT 1440
#define AUDIO_TARGET 2400       // stereo frames kept queued in OpenEmu: 50 ms

// Buttons in the order of OEX360Button, up to the analog controls.
static const uint16_t kButtonMasks[OEX360LeftTrigger] = {
    [OEX360ButtonUp] = XE_BTN_UP,           [OEX360ButtonDown] = XE_BTN_DOWN,
    [OEX360ButtonLeft] = XE_BTN_LEFT,       [OEX360ButtonRight] = XE_BTN_RIGHT,
    [OEX360ButtonA] = XE_BTN_A,             [OEX360ButtonB] = XE_BTN_B,
    [OEX360ButtonX] = XE_BTN_X,             [OEX360ButtonY] = XE_BTN_Y,
    [OEX360ButtonLB] = XE_BTN_LB,           [OEX360ButtonRB] = XE_BTN_RB,
    [OEX360ButtonStickL] = XE_BTN_LS,       [OEX360ButtonStickR] = XE_BTN_RS,
    [OEX360ButtonStart] = XE_BTN_START,     [OEX360ButtonBack] = XE_BTN_BACK,
};

@interface XeniaCCGameCore () <OEX360SystemResponderClient>
- (void)receiveFrame:(const uint8_t *)pixels width:(int)width height:(int)height pitch:(int)pitch;
@end

static void videoCallback(const void *pixels, int width, int height, int bytesPerRow, void *user)
{
    [(__bridge XeniaCCGameCore *)user receiveFrame:pixels width:width height:height pitch:bytesPerRow];
}

@implementation XeniaCCGameCore
{
    uint32_t *_video;                   // BGRA frame shown by OpenEmu (its renderer needs one fixed buffer)
    OEIntRect _screenRect;
    BOOL _loaded;
    uint16_t _buttons[XE_EMBED_PLAYERS];
    float _analog[XE_EMBED_PLAYERS][OEX360ButtonCount - OEX360LeftTrigger];    // triggers, then the two sticks
}

- (instancetype)init
{
    if ((self = [super init])) {
        _screenRect = OEIntRectMake(0, 0, 1280, 720);
        _video = (uint32_t *)calloc((size_t)MAX_WIDTH * MAX_HEIGHT, sizeof(uint32_t));
    }
    return self;
}

- (void)dealloc
{
    free(_video);
}

#pragma mark - Loading

- (NSError *)loadError:(NSString *)description reason:(const char *)reason
{
    return [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
        NSLocalizedDescriptionKey: description,
        NSLocalizedRecoverySuggestionErrorKey: [NSString stringWithUTF8String:reason ?: ""] ?: @"" }];
}

- (BOOL)loadFileAtPath:(NSString *)path error:(NSError **)error
{
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    NSString *dylib = [bundle.privateFrameworksPath stringByAppendingPathComponent:@"libxenia_embed.dylib"];
    const char *problem = NULL;
    if (!resolveEngine(dylib.fileSystemRepresentation, &problem)) {
        if (error)
            *error = [self loadError:@"Xenia could not be loaded." reason:problem];
        return NO;
    }

    // Xenia keeps its settings, profile, saves, shader cache and logs in the Xbox360 folder.
    NSString *directory = [self.biosDirectoryPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Xbox360"];
    if (xenia.init(directory.fileSystemRepresentation)) {
        if (error)
            *error = [self loadError:@"Xenia could not start." reason:xenia.last_error()];
        return NO;
    }
    xenia.set_video_callback(videoCallback, (__bridge void *)self);
    if (xenia.launch(path.fileSystemRepresentation)) {
        if (error)
            *error = [self loadError:@"Xenia could not start this game." reason:xenia.last_error()];
        xenia.shutdown();
        return NO;
    }
    _loaded = YES;
    return YES;
}

#pragma mark - Running

- (void)executeFrame
{
    // The emulator runs on its own threads; OpenEmu's timer just collects the audio that is ready. Taking no more than
    // a short queue's worth is what makes the game wait on its sound and run at the right speed.
    OERingBuffer *ring = (OERingBuffer *)[self audioBufferAtIndex:0];
    size_t queued = ring.availableBytes / (2 * sizeof(int16_t));
    if (queued >= AUDIO_TARGET)
        return;
    int16_t chunk[AUDIO_TARGET * 2];
    size_t frames = xenia.read_audio(chunk, AUDIO_TARGET - queued);
    if (frames)
        [ring write:chunk maxLength:frames * 2 * sizeof(int16_t)];
}

- (void)setPauseEmulation:(BOOL)pauseEmulation
{
    [super setPauseEmulation:pauseEmulation];
    if (_loaded)
        xenia.set_paused(pauseEmulation);
}

- (void)resetEmulation
{
    // Xenia has no reset: an Xbox 360 game is closed and opened again.
}

- (void)stopEmulation
{
    if (_loaded) {
        _loaded = NO;
        xenia.shutdown();
    }
    [super stopEmulation];
}

#pragma mark - Video / audio

- (void)receiveFrame:(const uint8_t *)pixels width:(int)width height:(int)height pitch:(int)pitch
{
    if (width <= 0 || height <= 0)
        return;
    int columns = MIN(width, MAX_WIDTH), rows = MIN(height, MAX_HEIGHT);
    // The engine hands over RGBA with any alpha; OpenEmu wants opaque BGRA.
    for (int y = 0; y < rows; y++) {
        const uint32_t *source = (const uint32_t *)(pixels + (size_t)y * pitch);
        uint32_t *destination = _video + (size_t)y * MAX_WIDTH;
        for (int x = 0; x < columns; x++) {
            uint32_t p = source[x];
            destination[x] = 0xFF000000u | (p & 0x0000FF00u) | ((p & 0xFFu) << 16) | ((p >> 16) & 0xFFu);
        }
    }
    _screenRect = OEIntRectMake(0, 0, columns, rows);
}

- (OEGameCoreRendering)gameCoreRendering { return OEGameCoreRenderingBitmap; }
- (const void *)getVideoBufferWithHint:(void *)hint { return _video; }
- (OEIntSize)bufferSize { return OEIntSizeMake(MAX_WIDTH, MAX_HEIGHT); }
- (OEIntRect)screenRect { return _screenRect; }
- (OEIntSize)aspectSize { return OEIntSizeMake(16, 9); }     // whatever the game renders, the console shows it widescreen
- (uint32_t)pixelFormat { return OEPixelFormat_BGRA; }
- (uint32_t)pixelType { return OEPixelType_UNSIGNED_INT_8_8_8_8_REV; }   // bytes in memory: B, G, R, A
- (NSTimeInterval)frameInterval { return 60.0; }
- (NSUInteger)channelCount { return 2; }
- (double)audioSampleRate { return 48000.0; }

#pragma mark - Save states

// Xenia has no save states: a game keeps its own saves in the profile.
- (void)saveStateToFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotSaveStateError userInfo:@{
        NSLocalizedDescriptionKey: @"Xbox 360 games cannot use save states.",
        NSLocalizedRecoverySuggestionErrorKey: @"Save from inside the game, as on a real console." }]);
}

- (void)loadStateFromFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, nil);
}

#pragma mark - Input

- (void)sendInput:(NSUInteger)index
{
    if (!_loaded)
        return;
    const float *a = _analog[index];
    // _analog: left trigger, right trigger, left stick up/down/left/right, right stick up/down/left/right
    xenia.set_input((int)index, _buttons[index], a[0], a[1], a[5] - a[4], a[2] - a[3], a[9] - a[8], a[6] - a[7]);
}

- (oneway void)didPushX360Button:(OEX360Button)button forPlayer:(NSUInteger)player
{
    if (player < 1 || player > XE_EMBED_PLAYERS || button >= OEX360LeftTrigger)
        return;
    _buttons[player - 1] |= kButtonMasks[button];
    [self sendInput:player - 1];
}

- (oneway void)didReleaseX360Button:(OEX360Button)button forPlayer:(NSUInteger)player
{
    if (player < 1 || player > XE_EMBED_PLAYERS || button >= OEX360LeftTrigger)
        return;
    _buttons[player - 1] &= ~kButtonMasks[button];
    [self sendInput:player - 1];
}

- (oneway void)didMoveX360Analog:(OEX360Button)button withValue:(CGFloat)value forPlayer:(NSUInteger)player
{
    if (player < 1 || player > XE_EMBED_PLAYERS || button < OEX360LeftTrigger || button >= OEX360ButtonCount)
        return;
    _analog[player - 1][button - OEX360LeftTrigger] = (float)value;
    [self sendInput:player - 1];
}

@end
