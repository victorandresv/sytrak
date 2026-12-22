#import "RPCS3CCGameCore.h"
#import <OpenEmuBase/OERingBuffer.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include "rp_embed.h"

#pragma mark - The engine (libopenemu_rpcs3.dylib is loaded at run time)

static struct {
    void *handle;
    int (*start)(const char *, rp_video_callback, void *, char *, int);
    void (*set_pad)(int, uint32_t, uint8_t, uint8_t, uint8_t, uint8_t, uint8_t, uint8_t);
    int (*read_audio)(int16_t *, int);
    int (*progress)(char *, int, int *, int *);
    void (*set_paused)(int);
    void (*stop)(void);
} rpcs3;

static BOOL resolveEngine(const char *path, const char **problem)
{
    if (rpcs3.handle)
        return YES;
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        *problem = dlerror();
        return NO;
    }
#define RESOLVE(field, name) \
    if (!(*(void **)&rpcs3.field = dlsym(handle, name))) { *problem = name; return NO; }
    RESOLVE(start,      "rp_start")
    RESOLVE(set_pad,    "rp_set_pad")
    RESOLVE(read_audio, "rp_read_audio")
    RESOLVE(progress,   "rp_progress")
    RESOLVE(set_paused, "rp_set_paused")
    RESOLVE(stop,       "rp_stop")
#undef RESOLVE
    rpcs3.handle = handle;
    return YES;
}

#pragma mark - Core

#define MAX_WIDTH    1920
#define MAX_HEIGHT   1080
#define PLAYERS      4
#define AUDIO_TARGET 2400       // stereo frames kept queued in OpenEmu: 50 ms

// Buttons in the order of OEPS3Button, up to the analog sticks.
static const uint32_t kButtonMasks[OEPS3LeftAnalogUp] = {
    [OEPS3ButtonUp] = RP_UP,             [OEPS3ButtonDown] = RP_DOWN,
    [OEPS3ButtonLeft] = RP_LEFT,         [OEPS3ButtonRight] = RP_RIGHT,
    [OEPS3ButtonTriangle] = RP_TRIANGLE, [OEPS3ButtonCircle] = RP_CIRCLE,
    [OEPS3ButtonCross] = RP_CROSS,       [OEPS3ButtonSquare] = RP_SQUARE,
    [OEPS3ButtonL1] = RP_L1,             [OEPS3ButtonR1] = RP_R1,
    [OEPS3ButtonL2] = RP_L2,             [OEPS3ButtonR2] = RP_R2,
    [OEPS3ButtonL3] = RP_L3,             [OEPS3ButtonR3] = RP_R3,
    [OEPS3ButtonStart] = RP_START,       [OEPS3ButtonSelect] = RP_SELECT,
    [OEPS3ButtonHome] = RP_PS,
};

@interface RPCS3CCGameCore () <OEPS3SystemResponderClient>
- (void)receiveFrame:(const uint8_t *)pixels width:(int)width height:(int)height pitch:(int)pitch bgra:(BOOL)bgra;
@end

static void videoCallback(const void *pixels, int width, int height, int pitch, int isBGRA, void *user)
{
    [(__bridge RPCS3CCGameCore *)user receiveFrame:pixels width:width height:height pitch:pitch bgra:isBGRA != 0];
}

@implementation RPCS3CCGameCore
{
    uint32_t *_video;                   // BGRA frame shown by OpenEmu (its renderer needs one fixed buffer)
    OEIntRect _screenRect;
    BOOL _loaded;
    atomic_bool _pictureArrived;
    int _statusTick;
    uint32_t _buttons[PLAYERS];
    float _sticks[PLAYERS][OEPS3ButtonCount - OEPS3LeftAnalogUp];    // left up/down/left/right, then right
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

// The PS3 system software (dev_flash) is the user's own, from their RPCS3: copied once, only read there.
- (BOOL)prepareFirmwareIn:(NSString *)directory
{
    NSFileManager *files = NSFileManager.defaultManager;
    NSString *probe = @"sys/external/liblv2.sprx";
    NSString *target = [directory stringByAppendingPathComponent:@"rpcs3/dev_flash"];
    if ([files fileExistsAtPath:[target stringByAppendingPathComponent:probe]])
        return YES;
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *source = [support stringByAppendingPathComponent:@"rpcs3/dev_flash"];
    if (![files fileExistsAtPath:[source stringByAppendingPathComponent:probe]])
        return NO;

    NSString *partial = [target stringByAppendingString:@".part"];
    [files removeItemAtPath:partial error:NULL];
    [files createDirectoryAtPath:target.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    if (![files copyItemAtPath:source toPath:partial error:NULL])
        return NO;
    [files removeItemAtPath:target error:NULL];      // an earlier, incomplete one
    return [files moveItemAtPath:partial toPath:target error:NULL];
}

- (BOOL)loadFileAtPath:(NSString *)path error:(NSError **)error
{
    // RPCS3 keeps its settings, saves, compiled code and logs in the PlayStation3 folder. It reads the location
    // from the environment, so this goes before loading it.
    NSString *directory = [self.biosDirectoryPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"PlayStation3"];
    setenv("RPCS3_CONFIG_DIR", directory.fileSystemRepresentation, 1);
    if (![self prepareFirmwareIn:directory]) {
        if (error)
            *error = [self loadError:@"The PlayStation 3 system software is missing."
                              reason:"Install the RPCS3 app, use its File > Install Firmware with the update from playstation.com, and open the game again."];
        return NO;
    }

    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    NSString *dylib = [bundle.privateFrameworksPath stringByAppendingPathComponent:@"libopenemu_rpcs3.dylib"];
    const char *problem = NULL;
    if (!resolveEngine(dylib.fileSystemRepresentation, &problem)) {
        if (error)
            *error = [self loadError:@"RPCS3 could not be loaded." reason:problem];
        return NO;
    }

    char message[512] = "";
    if (!rpcs3.start(path.fileSystemRepresentation, videoCallback, (__bridge void *)self, message, sizeof(message))) {
        if (error)
            *error = [self loadError:@"RPCS3 could not start this game." reason:message];
        rpcs3.stop();
        return NO;
    }
    _loaded = YES;
    return YES;
}

#pragma mark - Running

// Until the game draws something: say what is going on. The first launch of a game compiles its code for minutes,
// and RPCS3's own progress bar never reaches us (it only hands over frames that have a picture from the game).
- (void)drawStatus
{
    char what[200] = "";
    int done = 0, total = 0;
    BOOL busy = rpcs3.progress(what, sizeof(what), &done, &total) != 0;

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(_video, 1280, 720, 8, MAX_WIDTH * 4, space,
                                                 (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    CGContextSetRGBFillColor(context, 0, 0, 0, 1);
    CGContextFillRect(context, CGRectMake(0, 0, 1280, 720));

    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
    NSMutableParagraphStyle *centered = [NSMutableParagraphStyle new];
    centered.alignment = NSTextAlignmentCenter;
    void (^write)(NSString *, CGFloat, CGFloat, NSColor *) = ^(NSString *text, CGFloat y, CGFloat size, NSColor *color) {
        [text drawInRect:CGRectMake(40, y, 1200, size * 1.5) withAttributes:@{
            NSFontAttributeName: [NSFont systemFontOfSize:size], NSForegroundColorAttributeName: color,
            NSParagraphStyleAttributeName: centered }];
    };
    NSString *job = busy ? ([NSString stringWithUTF8String:what] ?: @"") : @"Starting…";
    write(job, 390, 34, NSColor.whiteColor);
    if (busy && total > 0) {
        write([NSString stringWithFormat:@"%d of %d", done, total], 290, 24, NSColor.lightGrayColor);
        CGContextSetRGBFillColor(context, 0.25, 0.25, 0.25, 1);
        CGContextFillRect(context, CGRectMake(340, 350, 600, 10));
        CGContextSetRGBFillColor(context, 0.2, 0.55, 1, 1);
        CGContextFillRect(context, CGRectMake(340, 350, 600.0 * done / total, 10));
    }
    write(@"The first launch of a PlayStation 3 game can take several minutes.", 190, 22, NSColor.grayColor);
    [NSGraphicsContext restoreGraphicsState];
    CGContextRelease(context);
}

- (void)executeFrame
{
    if (!atomic_load(&_pictureArrived) && _statusTick++ % 15 == 0)
        [self drawStatus];
    // The emulator runs on its own threads; OpenEmu's timer just collects the audio that is ready.
    OERingBuffer *ring = (OERingBuffer *)[self audioBufferAtIndex:0];
    size_t queued = ring.availableBytes / (2 * sizeof(int16_t));
    if (queued >= AUDIO_TARGET)
        return;
    int16_t chunk[AUDIO_TARGET * 2];
    int frames = rpcs3.read_audio(chunk, (int)(AUDIO_TARGET - queued));
    if (frames > 0)
        [ring write:chunk maxLength:frames * 2 * sizeof(int16_t)];
}

- (void)setPauseEmulation:(BOOL)pauseEmulation
{
    [super setPauseEmulation:pauseEmulation];
    if (_loaded)
        rpcs3.set_paused(pauseEmulation);
}

- (void)resetEmulation
{
    // A PS3 game is closed and opened again.
}

- (void)stopEmulation
{
    if (_loaded) {
        _loaded = NO;
        rpcs3.stop();
    }
    [super stopEmulation];
}

#pragma mark - Video / audio

- (void)receiveFrame:(const uint8_t *)pixels width:(int)width height:(int)height pitch:(int)pitch bgra:(BOOL)bgra
{
    if (width <= 0 || height <= 0)
        return;
    atomic_store(&_pictureArrived, true);
    int columns = MIN(width, MAX_WIDTH), rows = MIN(height, MAX_HEIGHT);
    // OpenEmu wants opaque BGRA.
    for (int y = 0; y < rows; y++) {
        const uint32_t *source = (const uint32_t *)(pixels + (size_t)y * pitch);
        uint32_t *destination = _video + (size_t)y * MAX_WIDTH;
        for (int x = 0; x < columns; x++) {
            uint32_t p = source[x];
            if (!bgra)
                p = (p & 0x0000FF00u) | ((p & 0xFFu) << 16) | ((p >> 16) & 0xFFu);
            destination[x] = 0xFF000000u | p;
        }
    }
    _screenRect = OEIntRectMake(0, 0, columns, rows);
}

- (OEGameCoreRendering)gameCoreRendering { return OEGameCoreRenderingBitmap; }
- (const void *)getVideoBufferWithHint:(void *)hint { return _video; }
- (OEIntSize)bufferSize { return OEIntSizeMake(MAX_WIDTH, MAX_HEIGHT); }
- (OEIntRect)screenRect { return _screenRect; }
- (OEIntSize)aspectSize { return OEIntSizeMake(16, 9); }
- (uint32_t)pixelFormat { return OEPixelFormat_BGRA; }
- (uint32_t)pixelType { return OEPixelType_UNSIGNED_INT_8_8_8_8_REV; }   // bytes in memory: B, G, R, A
- (NSTimeInterval)frameInterval { return 60.0; }
- (NSUInteger)channelCount { return 2; }
- (double)audioSampleRate { return 48000.0; }

#pragma mark - Save states

// A game keeps its own saves on the emulated hard disk.
- (void)saveStateToFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotSaveStateError userInfo:@{
        NSLocalizedDescriptionKey: @"PlayStation 3 games cannot use save states.",
        NSLocalizedRecoverySuggestionErrorKey: @"Save from inside the game, as on a real console." }]);
}

- (void)loadStateFromFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, nil);
}

#pragma mark - Input

static uint8_t stickByte(float positive, float negative)
{
    return (uint8_t)lroundf(128.0f + 127.0f * MAX(-1.0f, MIN(1.0f, positive - negative)));
}

- (void)sendInput:(NSUInteger)index
{
    if (!_loaded)
        return;
    const float *s = _sticks[index];
    uint32_t buttons = _buttons[index];
    rpcs3.set_pad((int)index, buttons, stickByte(s[3], s[2]), stickByte(s[1], s[0]), stickByte(s[7], s[6]), stickByte(s[5], s[4]),
                  buttons & RP_L2 ? 255 : 0, buttons & RP_R2 ? 255 : 0);
}

- (oneway void)didPushPS3Button:(OEPS3Button)button forPlayer:(NSUInteger)player
{
    if (player < 1 || player > PLAYERS || button >= OEPS3LeftAnalogUp)
        return;
    _buttons[player - 1] |= kButtonMasks[button];
    [self sendInput:player - 1];
}

- (oneway void)didReleasePS3Button:(OEPS3Button)button forPlayer:(NSUInteger)player
{
    if (player < 1 || player > PLAYERS || button >= OEPS3LeftAnalogUp)
        return;
    _buttons[player - 1] &= ~kButtonMasks[button];
    [self sendInput:player - 1];
}

- (oneway void)didMovePS3JoystickDirection:(OEPS3Button)button withValue:(CGFloat)value forPlayer:(NSUInteger)player
{
    if (player < 1 || player > PLAYERS || button < OEPS3LeftAnalogUp || button >= OEPS3ButtonCount)
        return;
    _sticks[player - 1][button - OEPS3LeftAnalogUp] = (float)value;
    [self sendInput:player - 1];
}

@end
