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

#import "XemuCCGameCore.h"
#import <OpenEmuBase/OERingBuffer.h>
#include "xemu_embed.h"

#define MAX_WIDTH    1920
#define MAX_HEIGHT   1080
#define AUDIO_TARGET 7680       // bytes kept queued in OpenEmu's buffer: 40 ms. OpenEmu plays nothing
                                // unless twice the device's request is queued: raise this for large device buffers.

@interface XemuCCGameCore () <OEXboxSystemResponderClient>
- (void)receiveFrame:(const uint32_t *)pixels width:(int)width height:(int)height bottomUp:(BOOL)bottomUp;
@end

static void videoCallback(const void *pixels, int width, int height, int bottomUp, void *user)
{
    [(__bridge XemuCCGameCore *)user receiveFrame:(const uint32_t *)pixels width:width height:height bottomUp:bottomUp != 0];
}

static NSError *loadError(NSString *description, NSString *suggestion)
{
    return [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
        NSLocalizedDescriptionKey: description, NSLocalizedRecoverySuggestionErrorKey: suggestion }];
}

// The signature of an Xbox file system, 64 KiB into the game partition.
static BOOL hasXboxSignature(NSFileHandle *file, unsigned long long partition)
{
    [file seekToFileOffset:partition + 0x10000];
    return [[file readDataOfLength:20] isEqualToData:[@"MICROSOFT*XBOX*MEDIA" dataUsingEncoding:NSASCIIStringEncoding]];
}

@implementation XemuCCGameCore
{
    uint32_t *_video;           // BGRA frame shown by OpenEmu (its renderer needs one fixed buffer)
    OEIntRect _screenRect;
    OEIntSize _aspectSize;
    BOOL _loaded;
    uint16_t _buttons;
    float _analog[10];          // triggers, then left stick up/down/left/right, then the right stick's
}

- (instancetype)init
{
    if ((self = [super init])) {
        _screenRect = OEIntRectMake(0, 0, 640, 480);
        _aspectSize = OEIntSizeMake(4, 3);
        _video = (uint32_t *)calloc((size_t)MAX_WIDTH * MAX_HEIGHT, sizeof(uint32_t));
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
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSString *biosDirectory = self.biosDirectoryPath;
    NSString *dataDirectory = [biosDirectory.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Xbox"];
    [fileManager createDirectoryAtPath:dataDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    [fileManager createDirectoryAtPath:biosDirectory withIntermediateDirectories:YES attributes:nil error:nil];

    // The console's ROMs and disk belong to the user and go in OpenEmu's BIOS folder.
    NSString *(^find)(NSArray<NSString *> *) = ^NSString *(NSArray<NSString *> *names) {
        for (NSString *name in names) {
            NSString *file = [biosDirectory stringByAppendingPathComponent:name];
            if ([fileManager fileExistsAtPath:file])
                return file;
        }
        return nil;
    };
    NSString *bootrom = find(@[@"mcpx_1.0.bin"]);
    NSString *flashrom = find(@[@"xbox_bios.bin", @"Complex_4627.bin", @"Complex_4627v1.03.bin"]);
    NSString *diskTemplate = find(@[@"xbox_hdd.qcow2"]);
    // The console writes its saves to the disk: it gets its own copy, made on the first run.
    NSString *disk = [dataDirectory stringByAppendingPathComponent:@"xbox_hdd.qcow2"];
    if (![fileManager fileExistsAtPath:disk] && diskTemplate)
        [fileManager copyItemAtPath:diskTemplate toPath:disk error:nil];
    if (!bootrom || !flashrom || ![fileManager fileExistsAtPath:disk]) {
        if (error)
            *error = loadError(@"Xbox system files not found.", [NSString stringWithFormat:
                @"Copy these files into the BIOS folder:\n"
                @"• mcpx_1.0.bin (MCPX boot ROM of your console)\n"
                @"• xbox_bios.bin or Complex_4627.bin (flash BIOS)\n"
                @"• xbox_hdd.qcow2 (hard disk image)\n\n%@", biosDirectory]);
        return NO;
    }

    NSFileHandle *game = [NSFileHandle fileHandleForReadingAtPath:path];
    BOOL fullDump = game && !hasXboxSignature(game, 0) && hasXboxSignature(game, 0x18300000);
    [game closeFile];
    if (fullDump) {
        if (error)
            *error = loadError(@"This is a full disc dump.",
                               @"xemu only reads XISO images. Convert it with extract-xiso (extract-xiso -r) and add the result.");
        return NO;
    }

    xemu_embed_files files = {
        .data_dir = [dataDirectory stringByAppendingString:@"/"].fileSystemRepresentation,
        .bootrom = bootrom.fileSystemRepresentation,
        .flashrom = flashrom.fileSystemRepresentation,
        .hdd = disk.fileSystemRepresentation,
        .dvd = path.fileSystemRepresentation,
    };
    xemu_embed_set_video_callback(videoCallback, (__bridge void *)self);
    if (xemu_embed_start(&files)) {
        if (error)
            *error = loadError(@"xemu could not start.", [NSString stringWithFormat:@"%s", xemu_embed_error()]);
        return NO;
    }
    _loaded = YES;
    return YES;
}

#pragma mark - Running

- (void)executeFrame
{
    // The emulator runs on its own threads; OpenEmu's timer just collects the audio that is ready. Taking no more
    // than a short queue's worth is what makes the emulated sound hardware wait and run at the right speed.
    OERingBuffer *ring = (OERingBuffer *)[self audioBufferAtIndex:0];
    NSUInteger queued = ring.availableBytes;
    if (queued >= AUDIO_TARGET)
        return;
    uint8_t chunk[AUDIO_TARGET];
    int bytes = xemu_embed_read_audio(chunk, (int)(AUDIO_TARGET - queued));
    if (bytes > 0)
        [ring write:chunk maxLength:bytes];
}

- (void)setPauseEmulation:(BOOL)pauseEmulation
{
    [super setPauseEmulation:pauseEmulation];
    if (_loaded)
        xemu_embed_set_paused(pauseEmulation);
}

- (void)resetEmulation
{
    if (_loaded)
        xemu_embed_reset();
}

- (void)stopEmulation
{
    if (_loaded) {
        _loaded = NO;
        xemu_embed_stop();
    }
    [super stopEmulation];
}

#pragma mark - Video / audio

- (void)receiveFrame:(const uint32_t *)pixels width:(int)width height:(int)height bottomUp:(BOOL)bottomUp
{
    if (width <= 0 || height <= 0)
        return;
    int columns = MIN(width, MAX_WIDTH), rows = MIN(height, MAX_HEIGHT);
    // The console's picture can carry any alpha; OpenEmu wants an opaque one, top row first.
    for (int y = 0; y < rows; y++) {
        const uint32_t *source = pixels + (size_t)(bottomUp ? height - 1 - y : y) * width;
        uint32_t *destination = _video + (size_t)y * MAX_WIDTH;
        for (int x = 0; x < columns; x++)
            destination[x] = source[x] | 0xFF000000u;
    }
    _screenRect = OEIntRectMake(0, 0, columns, rows);
    // 640x480 and 720x480 are shown at 4:3; the high definition modes are widescreen.
    _aspectSize = columns * 9 >= rows * 16 ? OEIntSizeMake(16, 9) : OEIntSizeMake(4, 3);
}

- (OEGameCoreRendering)gameCoreRendering { return OEGameCoreRenderingBitmap; }
- (const void *)getVideoBufferWithHint:(void *)hint { return _video; }
- (OEIntSize)bufferSize { return OEIntSizeMake(MAX_WIDTH, MAX_HEIGHT); }
- (OEIntRect)screenRect { return _screenRect; }
- (OEIntSize)aspectSize { return _aspectSize; }
- (uint32_t)pixelFormat { return OEPixelFormat_BGRA; }
- (uint32_t)pixelType { return OEPixelType_UNSIGNED_INT_8_8_8_8_REV; }   // bytes in memory: B, G, R, A
- (NSTimeInterval)frameInterval { return 60.0; }
- (NSUInteger)channelCount { return 2; }
- (double)audioSampleRate { return 48000.0; }

#pragma mark - Save states

// ponytail: no save states yet; xemu has snapshots inside the qcow2 disk, to be wired up if wanted.
- (void)saveStateToFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotSaveStateError userInfo:@{
        NSLocalizedDescriptionKey: @"Xbox games cannot use save states yet.",
        NSLocalizedRecoverySuggestionErrorKey: @"Save from inside the game, as on a real console." }]);
}

- (void)loadStateFromFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(NO, nil);
}

#pragma mark - Input

static const uint16_t kButtonMasks[OEXboxLeftTrigger] = {
    [OEXboxButtonUp] = XEMU_PAD_UP,             [OEXboxButtonDown] = XEMU_PAD_DOWN,
    [OEXboxButtonLeft] = XEMU_PAD_LEFT,         [OEXboxButtonRight] = XEMU_PAD_RIGHT,
    [OEXboxButtonA] = XEMU_PAD_A,               [OEXboxButtonB] = XEMU_PAD_B,
    [OEXboxButtonX] = XEMU_PAD_X,               [OEXboxButtonY] = XEMU_PAD_Y,
    [OEXboxButtonWhite] = XEMU_PAD_WHITE,       [OEXboxButtonBlack] = XEMU_PAD_BLACK,
    [OEXboxButtonStickL] = XEMU_PAD_LSTICK,     [OEXboxButtonStickR] = XEMU_PAD_RSTICK,
    [OEXboxButtonStart] = XEMU_PAD_START,       [OEXboxButtonBack] = XEMU_PAD_BACK,
};

static int16_t axis(float positive, float negative)
{
    return (int16_t)(MAX(-1.0f, MIN(1.0f, positive - negative)) * 32767.0f);
}

- (void)sendInput
{
    if (!_loaded)
        return;
    const float *a = _analog;
    const int16_t axes[6] = { axis(a[0], 0), axis(a[1], 0), axis(a[5], a[4]), axis(a[2], a[3]), axis(a[9], a[8]), axis(a[6], a[7]) };
    xemu_embed_set_pad(_buttons, axes);
}

- (oneway void)didPushXboxButton:(OEXboxButton)button forPlayer:(NSUInteger)player
{
    if (player != 1 || button >= OEXboxLeftTrigger)
        return;
    _buttons |= kButtonMasks[button];
    [self sendInput];
}

- (oneway void)didReleaseXboxButton:(OEXboxButton)button forPlayer:(NSUInteger)player
{
    if (player != 1 || button >= OEXboxLeftTrigger)
        return;
    _buttons &= ~kButtonMasks[button];
    [self sendInput];
}

- (oneway void)didMoveXboxAnalog:(OEXboxButton)button withValue:(CGFloat)value forPlayer:(NSUInteger)player
{
    if (player != 1 || button < OEXboxLeftTrigger || button >= OEXboxButtonCount)
        return;
    _analog[button - OEXboxLeftTrigger] = (float)value;
    [self sendInput];
}

@end
