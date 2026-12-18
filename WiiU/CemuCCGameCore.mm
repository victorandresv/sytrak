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


#import "CemuCCGameCore.h"
#import <OpenEmuBase/OERingBuffer.h>
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>
#include "cemu_embed.h"

#pragma mark - The engine (libcemu_embed.dylib is loaded at run time)

static struct {
    void *handle;
    int (*init)(const char *dataDir, const char *userDir, int width, int height);
    void (*set_video_callback)(cemu_video_cb, void *);
    int (*launch)(const char *gamePath);
    size_t (*read_audio)(int16_t *dst, size_t frames);
    void (*set_input)(uint32_t buttons, float leftX, float leftY, float rightX, float rightY);
    void (*set_pad_enabled)(int);
    void (*set_touch)(int down, float x, float y);
    void (*set_paused)(int);
    const char *(*last_error)(void);
    void (*shutdown)(void);
} cemu;

static bool resolveEngine(const char *path, const char **problem)
{
    if (cemu.handle)
        return true;
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        *problem = dlerror();
        return false;
    }
#define RESOLVE(field, name) \
    if (!(*(void **)&cemu.field = dlsym(handle, name))) { *problem = name; return false; }
    RESOLVE(init,               "cemu_embed_init")
    RESOLVE(set_video_callback, "cemu_embed_set_video_callback")
    RESOLVE(launch,             "cemu_embed_launch")
    RESOLVE(read_audio,         "cemu_embed_read_audio")
    RESOLVE(set_input,          "cemu_embed_set_input")
    RESOLVE(set_pad_enabled,    "cemu_embed_set_pad_enabled")
    RESOLVE(set_touch,          "cemu_embed_set_touch")
    RESOLVE(set_paused,         "cemu_embed_set_paused")
    RESOLVE(last_error,         "cemu_embed_last_error")
    RESOLVE(shutdown,           "cemu_embed_shutdown")
#undef RESOLVE
    cemu.handle = handle;
    return true;
}

#pragma mark - Core

#define AUDIO_CHUNK 4096        // frames pulled from the engine per OpenEmu frame at most

static NSString *const kScreenTV = @"TV";
static NSString *const kScreenPad = @"GamePad";
static NSString *const kScreenKey = @"screen";

@interface CemuCCGameCore () <OEWiiUSystemResponderClient>
- (void)receiveFrame:(const uint32_t *)pixels width:(int)width height:(int)height pitch:(int)pitch pad:(BOOL)isPad;
@end

static void videoCallback(const void *pixels, int width, int height, int bytesPerRow, int isPad, void *user)
{
    [(__bridge CemuCCGameCore *)user receiveFrame:(const uint32_t *)pixels width:width height:height pitch:bytesPerRow pad:isPad != 0];
}

@implementation CemuCCGameCore
{
    uint32_t *_video;                   // BGRA frame shown by OpenEmu (its renderer needs one fixed buffer)
    OEIntRect _screenRect;
    OEIntSize _aspectSize;
    NSArray<NSMutableDictionary *> *_displayModes;
    BOOL _showPad;                      // which of the engine's two screens OpenEmu shows
    BOOL _loaded;
    uint32_t _buttons;
    float _stick[8];                    // left stick up/down/left/right, then the right stick's
}

- (instancetype)init
{
    if ((self = [super init])) {
        _screenRect = OEIntRectMake(0, 0, CEMU_TV_WIDTH, CEMU_TV_HEIGHT);
        _aspectSize = OEIntSizeMake(16, 9);
        _video = (uint32_t *)calloc((size_t)CEMU_TV_WIDTH * CEMU_TV_HEIGHT, sizeof(uint32_t));
    }
    return self;
}

- (void)dealloc
{
    free(_video);
}

#pragma mark - Loading

- (BOOL)loadFileAtPath:(NSString *)path error:(NSError **)error
{
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    NSString *dylib = [bundle.privateFrameworksPath stringByAppendingPathComponent:@"libcemu_embed.dylib"];
    const char *problem = NULL;
    if (!resolveEngine(dylib.fileSystemRepresentation, &problem)) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"Cemu could not be loaded.",
                NSLocalizedRecoverySuggestionErrorKey: [NSString stringWithFormat:@"%s", problem] }];
        return NO;
    }

    // Cemu keeps its settings, saves, shader cache and the emulated flash memory in the Wii U folder. The disc keys
    // (keys.txt, the file Cemu itself uses) belong to the user: they go in OpenEmu's BIOS folder.
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *biosDirectory = self.biosDirectoryPath;
    NSString *userDirectory = [biosDirectory.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"WiiU"];
    [fileManager createDirectoryAtPath:userDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    [fileManager createDirectoryAtPath:biosDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *keys = [biosDirectory stringByAppendingPathComponent:@"keys.txt"];
    if (![fileManager fileExistsAtPath:keys]) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"Wii U disc keys not found.",
                NSLocalizedRecoverySuggestionErrorKey: [NSString stringWithFormat:
                    @"Copy the keys.txt file that Cemu uses into the BIOS folder:\n%@", biosDirectory] }];
        return NO;
    }
    NSString *link = [userDirectory stringByAppendingPathComponent:@"keys.txt"];
    [fileManager removeItemAtPath:link error:nil];
    [fileManager createSymbolicLinkAtPath:link withDestinationPath:keys error:nil];

    _showPad = [self.displayModeInfo[kScreenKey] isEqual:kScreenPad];
    NSString *dataDirectory = [bundle.resourcePath stringByAppendingPathComponent:@"CemuData"];
    if (cemu.init(dataDirectory.fileSystemRepresentation, userDirectory.fileSystemRepresentation, CEMU_TV_WIDTH, CEMU_TV_HEIGHT)) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"Cemu could not start.",
                NSLocalizedRecoverySuggestionErrorKey: [NSString stringWithUTF8String:cemu.last_error()] }];
        return NO;
    }
    cemu.set_video_callback(videoCallback, (__bridge void *)self);
    cemu.set_pad_enabled(_showPad);
    if (cemu.launch(path.fileSystemRepresentation)) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"Cemu could not start this game.",
                NSLocalizedRecoverySuggestionErrorKey: [NSString stringWithUTF8String:cemu.last_error()] }];
        cemu.shutdown();
        return NO;
    }
    // Cemu has just created its Metal layers on this thread, which opened an implicit Core Animation transaction. Nothing on
    // this thread ever commits it, and OpenEmu's own begin/commit pair (the layer that shows the game) is nested inside it, so
    // the picture only reached the window when the thread died, a minute later or never: a black window. Commit it now.
    [CATransaction flush];
    _loaded = YES;
    return YES;
}

#pragma mark - Running

- (void)executeFrame
{
    // The engine produces its own frames and, as it needs room, audio; OpenEmu's timer just collects the audio that is ready.
    // Pulling only what fits keeps the engine's own buffer full, which is what makes it wait and run at the right speed.
    id<OEAudioBuffer> ring = [self audioBufferAtIndex:0];
    size_t room = [(NSObject *)ring respondsToSelector:@selector(freeBytes)] ? [(OERingBuffer *)ring freeBytes] / (2 * sizeof(int16_t)) : AUDIO_CHUNK;
    int16_t chunk[AUDIO_CHUNK * 2];
    size_t frames = room ? cemu.read_audio(chunk, MIN(room, (size_t)AUDIO_CHUNK)) : 0;
    if (frames)
        [ring write:chunk maxLength:frames * 2 * sizeof(int16_t)];
}

- (void)setPauseEmulation:(BOOL)pauseEmulation
{
    [super setPauseEmulation:pauseEmulation];
    if (_loaded)
        cemu.set_paused(pauseEmulation);
}

- (void)resetEmulation
{
    // Cemu has no reset: a Wii U game is closed and opened again.
}

- (void)stopEmulation
{
    if (_loaded) {
        _loaded = NO;
        cemu.set_video_callback(NULL, NULL);
        cemu.shutdown();
    }
    [super stopEmulation];
}

#pragma mark - Video / audio

- (void)receiveFrame:(const uint32_t *)pixels width:(int)width height:(int)height pitch:(int)pitch pad:(BOOL)isPad
{
    if (isPad != _showPad || width <= 0 || height <= 0 || width > CEMU_TV_WIDTH || height > CEMU_TV_HEIGHT)
        return;
    // The Metal drawable can carry a zero alpha in the black areas; OpenEmu wants an opaque picture.
    for (int y = 0; y < height; y++) {
        const uint32_t *source = (const uint32_t *)((const uint8_t *)pixels + (size_t)y * pitch);
        uint32_t *destination = _video + (size_t)y * CEMU_TV_WIDTH;
        for (int x = 0; x < width; x++)
            destination[x] = source[x] | 0xFF000000u;
    }
    if (width != _screenRect.size.width || height != _screenRect.size.height) {
        _screenRect = OEIntRectMake(0, 0, width, height);
        _aspectSize = OEIntSizeMake(width, height);
    }
}

- (OEGameCoreRendering)gameCoreRendering { return OEGameCoreRenderingBitmap; }
- (const void *)getVideoBufferWithHint:(void *)hint { return _video; }
- (OEIntSize)bufferSize { return OEIntSizeMake(CEMU_TV_WIDTH, CEMU_TV_HEIGHT); }
- (OEIntRect)screenRect { return _screenRect; }
- (OEIntSize)aspectSize { return _aspectSize; }
- (uint32_t)pixelFormat { return OEPixelFormat_BGRA; }
- (uint32_t)pixelType { return OEPixelType_UNSIGNED_INT_8_8_8_8_REV; }   // bytes in memory: B, G, R, A
- (NSTimeInterval)frameInterval { return 60.0; }
- (NSUInteger)channelCount { return 2; }
- (double)audioSampleRate { return 48000.0; }

#pragma mark - Display mode: which screen to show

- (NSArray<NSDictionary<NSString *, id> *> *)displayModes
{
    if (!_displayModes) {
        NSMutableArray *modes = [NSMutableArray arrayWithObject:@{ OEGameCoreDisplayModeLabelKey : @"Screen" }];
        for (NSString *name in @[kScreenTV, kScreenPad])
            [modes addObject:[@{ OEGameCoreDisplayModeNameKey : name,
                                 OEGameCoreDisplayModePrefKeyNameKey : kScreenKey,
                                 OEGameCoreDisplayModeStateKey : @([name isEqual:kScreenPad] == _showPad) } mutableCopy]];
        _displayModes = modes;
    }
    return _displayModes;
}

- (void)changeDisplayWithMode:(NSString *)displayMode
{
    if (![displayMode isEqual:kScreenTV] && ![displayMode isEqual:kScreenPad])
        return;
    for (NSMutableDictionary *mode in [self displayModes])
        if (mode[OEGameCoreDisplayModeNameKey])
            mode[OEGameCoreDisplayModeStateKey] = @([mode[OEGameCoreDisplayModeNameKey] isEqual:displayMode]);
    _showPad = [displayMode isEqual:kScreenPad];
    if (_loaded)
        cemu.set_pad_enabled(_showPad);     // the GamePad is only drawn while somebody looks at it
    _screenRect = _showPad ? OEIntRectMake(0, 0, CEMU_PAD_WIDTH, CEMU_PAD_HEIGHT) : OEIntRectMake(0, 0, CEMU_TV_WIDTH, CEMU_TV_HEIGHT);
    _aspectSize = OEIntSizeMake(_screenRect.size.width, _screenRect.size.height);
}

#pragma mark - Save states

// Cemu has no save states: a game keeps its own saves in the emulated flash memory.
- (void)saveStateToFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotSaveStateError userInfo:@{
        NSLocalizedDescriptionKey: @"Wii U games cannot use save states.",
        NSLocalizedRecoverySuggestionErrorKey: @"Save from inside the game, as on a real console." }]);
}

- (void)loadStateFromFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, nil);
}

#pragma mark - Input

// The mouse over the GamePad picture is a finger on its touch screen (only while the GamePad is the screen shown).
- (void)touchAtPoint:(OEIntPoint)point down:(BOOL)down
{
    if (!_loaded || !_showPad)
        return;
    cemu.set_touch(down, (float)point.x / CEMU_PAD_WIDTH, (float)point.y / CEMU_PAD_HEIGHT);
}

- (oneway void)mouseMovedAtPoint:(OEIntPoint)point { }
- (oneway void)leftMouseDownAtPoint:(OEIntPoint)point { [self touchAtPoint:point down:YES]; }
- (oneway void)leftMouseUp { if (_loaded) cemu.set_touch(0, 0, 0); }

static uint32_t maskForButton(OEWiiUButton button)
{
    switch (button) {
    case OEWiiUButtonA:      return CEMU_BTN_A;
    case OEWiiUButtonB:      return CEMU_BTN_B;
    case OEWiiUButtonX:      return CEMU_BTN_X;
    case OEWiiUButtonY:      return CEMU_BTN_Y;
    case OEWiiUButtonL:      return CEMU_BTN_L;
    case OEWiiUButtonR:      return CEMU_BTN_R;
    case OEWiiUButtonZL:     return CEMU_BTN_ZL;
    case OEWiiUButtonZR:     return CEMU_BTN_ZR;
    case OEWiiUButtonPlus:   return CEMU_BTN_PLUS;
    case OEWiiUButtonMinus:  return CEMU_BTN_MINUS;
    case OEWiiUButtonHome:   return CEMU_BTN_HOME;
    case OEWiiUButtonUp:     return CEMU_BTN_UP;
    case OEWiiUButtonDown:   return CEMU_BTN_DOWN;
    case OEWiiUButtonLeft:   return CEMU_BTN_LEFT;
    case OEWiiUButtonRight:  return CEMU_BTN_RIGHT;
    case OEWiiUButtonStickL: return CEMU_BTN_STICK_L;
    case OEWiiUButtonStickR: return CEMU_BTN_STICK_R;
    default:                 return 0;
    }
}

- (void)sendInput
{
    if (!_loaded)
        return;
    cemu.set_input(_buttons, _stick[3] - _stick[2], _stick[0] - _stick[1], _stick[7] - _stick[6], _stick[4] - _stick[5]);
}

- (oneway void)didPushWiiUButton:(OEWiiUButton)button forPlayer:(NSUInteger)player
{
    if (player != 1)
        return;
    _buttons |= maskForButton(button);
    [self sendInput];
}

- (oneway void)didReleaseWiiUButton:(OEWiiUButton)button forPlayer:(NSUInteger)player
{
    if (player != 1)
        return;
    _buttons &= ~maskForButton(button);
    [self sendInput];
}

- (oneway void)didMoveWiiUJoystickDirection:(OEWiiUButton)button withValue:(CGFloat)value forPlayer:(NSUInteger)player
{
    if (player != 1 || button < OEWiiULeftAnalogUp || button > OEWiiURightAnalogRight)
        return;
    _stick[button - OEWiiULeftAnalogUp] = (float)value;     // 0-3 left stick, 4-7 right stick (up, down, left, right)
    [self sendInput];
}

@end
