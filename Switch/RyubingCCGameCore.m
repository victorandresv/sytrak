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

#import "RyubingCCGameCore.h"
#import <OpenEmuBase/OERingBuffer.h>
#import <QuartzCore/QuartzCore.h>
#include "switch_embed.h"

#define VIDEO_WIDTH  1920       // docked
#define VIDEO_HEIGHT 1080
#define AUDIO_CHUNK  16384      // bytes pulled from the engine per OpenEmu frame at most

@interface RyubingCCGameCore () <OESwitchSystemResponderClient>
- (void)receiveFrame:(const uint32_t *)pixels width:(int)width height:(int)height pitch:(int)pitch;
@end

static void videoCallback(const void *pixels, int width, int height, int bytesPerRow, void *user)
{
    [(__bridge RyubingCCGameCore *)user receiveFrame:(const uint32_t *)pixels width:width height:height pitch:bytesPerRow];
}

static NSError *loadError(NSString *description, NSString *suggestion)
{
    return [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
        NSLocalizedDescriptionKey: description, NSLocalizedRecoverySuggestionErrorKey: suggestion }];
}

@implementation RyubingCCGameCore
{
    uint32_t *_video;           // BGRA frame shown by OpenEmu (its renderer needs one fixed buffer)
    OEIntRect _screenRect;
    BOOL _loaded;
    uint32_t _buttons;
    float _stick[8];            // left stick up/down/left/right, then the right stick's
}

- (instancetype)init
{
    if ((self = [super init])) {
        _screenRect = OEIntRectMake(0, 0, VIDEO_WIDTH, VIDEO_HEIGHT);
        _video = (uint32_t *)calloc((size_t)VIDEO_WIDTH * VIDEO_HEIGHT, sizeof(uint32_t));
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
    // Ryubing keeps its settings, saves, shader cache and the emulated console storage in the Switch folder.
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *biosDirectory = self.biosDirectoryPath;
    NSString *dataDirectory = [biosDirectory.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Switch"];
    NSString *systemDirectory = [dataDirectory stringByAppendingPathComponent:@"system"];
    [fileManager createDirectoryAtPath:systemDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    [fileManager createDirectoryAtPath:biosDirectory withIntermediateDirectories:YES attributes:nil error:nil];

    // The console's keys and firmware belong to the user: the keys go in OpenEmu's BIOS folder.
    for (NSString *name in @[@"prod.keys", @"title.keys"]) {
        NSString *file = [biosDirectory stringByAppendingPathComponent:name];
        if (![fileManager fileExistsAtPath:file])
            continue;
        NSString *link = [systemDirectory stringByAppendingPathComponent:name];
        [fileManager removeItemAtPath:link error:nil];
        [fileManager createSymbolicLinkAtPath:link withDestinationPath:file error:nil];
    }
    if (![fileManager fileExistsAtPath:[systemDirectory stringByAppendingPathComponent:@"prod.keys"]]) {
        if (error)
            *error = loadError(@"Nintendo Switch keys not found.", [NSString stringWithFormat:
                @"Copy the prod.keys and title.keys files of your console into the BIOS folder:\n%@", biosDirectory]);
        return NO;
    }
    NSString *firmware = [dataDirectory stringByAppendingPathComponent:@"bis/system/Contents/registered"];
    if ([fileManager contentsOfDirectoryAtPath:firmware error:nil].count == 0) {
        if (error)
            *error = loadError(@"Nintendo Switch firmware not found.", [NSString stringWithFormat:
                @"Copy the bis/system/Contents folder of a Ryujinx that has the firmware installed to:\n%@",
                firmware.stringByDeletingLastPathComponent]);
        return NO;
    }

    NSString *resources = [NSBundle bundleForClass:[self class]].resourcePath;
    if (ryu_embed_init([resources stringByAppendingPathComponent:@"dotnet"].fileSystemRepresentation,
                       [resources stringByAppendingPathComponent:@"managed"].fileSystemRepresentation,
                       dataDirectory.fileSystemRepresentation)) {
        if (error)
            *error = loadError(@"Ryubing could not start.", [NSString stringWithFormat:@"%s", ryu_embed_last_error()]);
        return NO;
    }
    ryu_embed_set_video_callback(videoCallback, (__bridge void *)self);
    if (ryu_embed_launch(path.fileSystemRepresentation, VIDEO_WIDTH, VIDEO_HEIGHT)) {
        if (error)
            *error = loadError(@"Ryubing could not start this game.", [NSString stringWithFormat:@"%s", ryu_embed_last_error()]);
        ryu_embed_shutdown();
        return NO;
    }
    // The engine has just created its Metal layer on this thread, which opened an implicit Core Animation transaction that
    // nothing else commits, and OpenEmu's own would nest inside it: a black window (as with Cemu). Commit it now.
    [CATransaction flush];
    _loaded = YES;
    return YES;
}

#pragma mark - Running

- (void)executeFrame
{
    // The engine runs on its own threads; OpenEmu's timer just collects the audio that is ready. Pulling only what fits
    // keeps the engine's buffers full, which is what makes it wait and run at the right speed.
    id<OEAudioBuffer> ring = [self audioBufferAtIndex:0];
    size_t room = [(NSObject *)ring respondsToSelector:@selector(freeBytes)] ? [(OERingBuffer *)ring freeBytes] : AUDIO_CHUNK;
    uint8_t chunk[AUDIO_CHUNK];
    int bytes = ryu_embed_read_audio(chunk, (int)(MIN(room, sizeof chunk) & ~(size_t)3));      // whole stereo frames
    if (bytes > 0)
        [ring write:chunk maxLength:bytes];
}

- (void)setPauseEmulation:(BOOL)pauseEmulation
{
    [super setPauseEmulation:pauseEmulation];
    if (_loaded)
        ryu_embed_set_paused(pauseEmulation);
}

- (void)resetEmulation
{
    // Ryubing has no reset: a Switch game is closed and opened again.
}

- (void)stopEmulation
{
    if (_loaded) {
        _loaded = NO;
        ryu_embed_set_video_callback(NULL, NULL);
        ryu_embed_shutdown();
    }
    [super stopEmulation];
}

#pragma mark - Video / audio

- (void)receiveFrame:(const uint32_t *)pixels width:(int)width height:(int)height pitch:(int)pitch
{
    if (width <= 0 || height <= 0)
        return;
    int columns = MIN(width, VIDEO_WIDTH), rows = MIN(height, VIDEO_HEIGHT);
    // The game's texture can carry any alpha; OpenEmu wants an opaque picture.
    for (int y = 0; y < rows; y++) {
        const uint32_t *source = (const uint32_t *)((const uint8_t *)pixels + (size_t)y * pitch);
        uint32_t *destination = _video + (size_t)y * VIDEO_WIDTH;
        for (int x = 0; x < columns; x++)
            destination[x] = source[x] | 0xFF000000u;
    }
    _screenRect = OEIntRectMake(0, 0, columns, rows);
}

- (OEGameCoreRendering)gameCoreRendering { return OEGameCoreRenderingBitmap; }
- (const void *)getVideoBufferWithHint:(void *)hint { return _video; }
- (OEIntSize)bufferSize { return OEIntSizeMake(VIDEO_WIDTH, VIDEO_HEIGHT); }
- (OEIntRect)screenRect { return _screenRect; }
- (OEIntSize)aspectSize { return OEIntSizeMake(16, 9); }
- (uint32_t)pixelFormat { return OEPixelFormat_BGRA; }
- (uint32_t)pixelType { return OEPixelType_UNSIGNED_INT_8_8_8_8_REV; }   // bytes in memory: B, G, R, A
- (NSTimeInterval)frameInterval { return 60.0; }
- (NSUInteger)channelCount { return 2; }
- (double)audioSampleRate { return 48000.0; }

#pragma mark - Save states

// Ryubing has no save states: a game keeps its own saves in the emulated console storage.
- (void)saveStateToFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotSaveStateError userInfo:@{
        NSLocalizedDescriptionKey: @"Nintendo Switch games cannot use save states.",
        NSLocalizedRecoverySuggestionErrorKey: @"Save from inside the game, as on a real console." }]);
}

- (void)loadStateFromFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, nil);
}

#pragma mark - Input

// The mouse over the picture is a finger on the touch screen.
- (oneway void)mouseMovedAtPoint:(OEIntPoint)point { }

- (oneway void)leftMouseDownAtPoint:(OEIntPoint)point
{
    if (_loaded)
        ryu_embed_set_touch(1, (float)point.x / _screenRect.size.width, (float)point.y / _screenRect.size.height);
}

- (oneway void)leftMouseUp
{
    if (_loaded)
        ryu_embed_set_touch(0, 0, 0);
}

static const uint32_t kButtonMasks[OESwitchButtonCount] = {
    [OESwitchButtonUp] = RYU_BTN_UP,           [OESwitchButtonDown] = RYU_BTN_DOWN,
    [OESwitchButtonLeft] = RYU_BTN_LEFT,       [OESwitchButtonRight] = RYU_BTN_RIGHT,
    [OESwitchButtonA] = RYU_BTN_A,             [OESwitchButtonB] = RYU_BTN_B,
    [OESwitchButtonX] = RYU_BTN_X,             [OESwitchButtonY] = RYU_BTN_Y,
    [OESwitchButtonL] = RYU_BTN_L,             [OESwitchButtonR] = RYU_BTN_R,
    [OESwitchButtonZL] = RYU_BTN_ZL,           [OESwitchButtonZR] = RYU_BTN_ZR,
    [OESwitchButtonStickL] = RYU_BTN_STICK_L,  [OESwitchButtonStickR] = RYU_BTN_STICK_R,
    [OESwitchButtonPlus] = RYU_BTN_PLUS,       [OESwitchButtonMinus] = RYU_BTN_MINUS,
};

- (void)sendInput
{
    if (_loaded)
        ryu_embed_set_input(_buttons, _stick[3] - _stick[2], _stick[0] - _stick[1], _stick[7] - _stick[6], _stick[4] - _stick[5]);
}

- (oneway void)didPushSwitchButton:(OESwitchButton)button forPlayer:(NSUInteger)player
{
    if (player != 1 || button >= OESwitchButtonCount)
        return;
    _buttons |= kButtonMasks[button];
    [self sendInput];
}

- (oneway void)didReleaseSwitchButton:(OESwitchButton)button forPlayer:(NSUInteger)player
{
    if (player != 1 || button >= OESwitchButtonCount)
        return;
    _buttons &= ~kButtonMasks[button];
    [self sendInput];
}

- (oneway void)didMoveSwitchJoystickDirection:(OESwitchButton)button withValue:(CGFloat)value forPlayer:(NSUInteger)player
{
    if (player != 1 || button < OESwitchLeftAnalogUp || button > OESwitchRightAnalogRight)
        return;
    _stick[button - OESwitchLeftAnalogUp] = (float)value;     // 0-3 left stick, 4-7 right stick (up, down, left, right)
    [self sendInput];
}

@end
