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

#import "DolphinCCGameCore.h"
#import <OpenEmuBase/OERingBuffer.h>
#include <dlfcn.h>
#include "oe_dolphin.h"

#define MAX_PORTS 4
#define AUDIO_CAPACITY 4096     // stereo frames pulled per emulated frame, at most
#define VIDEO_W 1920            // OpenEmu's bitmap renderer needs a fixed buffer: frames are drawn into its top-left corner
#define VIDEO_H 1080

#pragma mark - Bridge (libdolphin_oe.dylib is loaded at run time, like Flycast's libretro build)

static struct {
    void *handle;
    bool (*init)(const char *, const char *);
    bool (*boot)(const char *);
    bool (*is_running)(void);
    void (*shutdown)(void);
    void (*set_paused)(bool);
    void (*reset)(void);
    bool (*copy_frame)(uint8_t *, int, int);
    void (*frame_size)(int *, int *);
    int  (*audio_rate)(void);
    int  (*pull_audio)(int16_t *, int);
    void (*set_input)(int, int, float);
    bool (*save_state)(const char *);
    bool (*load_state)(const char *);
} dol;

static bool resolveBridge(const char *path, const char **problem)
{
    if (dol.handle)
        return true;
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!handle) {
        *problem = dlerror();
        return false;
    }
#define RESOLVE(field, name) \
    if (!(*(void **)&dol.field = dlsym(handle, name))) { *problem = name; return false; }
    RESOLVE(init,       "oe_dolphin_init")
    RESOLVE(boot,       "oe_dolphin_boot")
    RESOLVE(is_running, "oe_dolphin_is_running")
    RESOLVE(shutdown,   "oe_dolphin_shutdown")
    RESOLVE(set_paused, "oe_dolphin_set_paused")
    RESOLVE(reset,      "oe_dolphin_reset")
    RESOLVE(copy_frame, "oe_dolphin_copy_frame")
    RESOLVE(frame_size, "oe_dolphin_frame_size")
    RESOLVE(audio_rate, "oe_dolphin_audio_rate")
    RESOLVE(pull_audio, "oe_dolphin_pull_audio")
    RESOLVE(set_input,  "oe_dolphin_set_input")
    RESOLVE(save_state, "oe_dolphin_save_state")
    RESOLVE(load_state, "oe_dolphin_load_state")
#undef RESOLVE
    dol.handle = handle;
    return true;
}

#pragma mark - Core

@interface DolphinCCGameCore () <OEGCSystemResponderClient>
@end

@implementation DolphinCCGameCore
{
    uint8_t *_video;                    // BGRA frame shown by OpenEmu (Metal backend order)
    OEIntRect _screenRect;              // the part of the buffer that holds the current frame
    OEIntSize _aspectSize;
    int16_t _audio[AUDIO_CAPACITY * 2];
    double _sampleRate;
    BOOL _booted;
    NSString *_pendingStatePath;
    float _stick[MAX_PORTS][8];         // analog up/down/left/right of the main stick, then the C stick
}

- (instancetype)init
{
    if ((self = [super init])) {
        _screenRect = OEIntRectMake(0, 0, 640, 480);
        _aspectSize = OEIntSizeMake(4, 3);
        _sampleRate = 48000.0;
        _video = (uint8_t *)calloc((size_t)VIDEO_W * VIDEO_H, 4);
    }
    return self;
}

- (void)dealloc
{
    free(_video);
}

- (BOOL)loadFileAtPath:(NSString *)path error:(NSError **)error
{
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];
    NSString *dylib = [bundle.privateFrameworksPath stringByAppendingPathComponent:@"libdolphin_oe.dylib"];
    const char *problem = NULL;
    if (!resolveBridge(dylib.fileSystemRepresentation, &problem)) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"Dolphin could not be loaded.",
                NSLocalizedRecoverySuggestionErrorKey: [NSString stringWithFormat:@"%s", problem] }];
        return NO;
    }

    // Dolphin's data (Sys) ships in the core; its user directory (config, memory cards, Wii NAND)
    // lives next to OpenEmu's BIOS folder.
    NSString *sysDir = [bundle.resourcePath stringByAppendingPathComponent:@"Sys"];
    NSString *userDir = [self.biosDirectoryPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"Dolphin"];
    [[NSFileManager defaultManager] createDirectoryAtPath:userDir withIntermediateDirectories:YES attributes:nil error:nil];

    if (!dol.init(sysDir.fileSystemRepresentation, userDir.fileSystemRepresentation)
        || !dol.boot(path.fileSystemRepresentation)) {
        if (error)
            *error = [NSError errorWithDomain:OEGameCoreErrorDomain code:OEGameCoreCouldNotLoadROMError userInfo:@{
                NSLocalizedDescriptionKey: @"Dolphin could not start this game." }];
        return NO;
    }
    _booted = YES;
    return YES;
}

- (void)executeFrame
{
    if (_pendingStatePath && dol.is_running()) {
        dol.load_state(_pendingStatePath.fileSystemRepresentation);
        _pendingStatePath = nil;
    }

    // The frame size follows the game (4:3 / 16:9, PAL / NTSC); the buffer itself never changes.
    int width = 0, height = 0;
    dol.frame_size(&width, &height);
    if (width > 0 && height > 0) {
        width = MIN(width, VIDEO_W);
        height = MIN(height, VIDEO_H);
        if (width != _screenRect.size.width || height != _screenRect.size.height) {
            _screenRect = OEIntRectMake(0, 0, width, height);
            _aspectSize = OEIntSizeMake(width, height);
        }
    }
    dol.copy_frame(_video, VIDEO_W * 4, VIDEO_H);

    // Dolphin runs in real time on its own threads, so one frame's worth of audio is pulled per call.
    int rate = dol.audio_rate();
    if (rate > 0 && rate != (int)_sampleRate) {
        _sampleRate = rate;
        [self.audioDelegate audioSampleRateDidChange];
    }
    int wanted = MIN(AUDIO_CAPACITY, (int)(_sampleRate / self.frameInterval));
    int got = dol.pull_audio(_audio, wanted);
    if (got > 0)
        [[self audioBufferAtIndex:0] write:_audio maxLength:(NSUInteger)got * 2 * sizeof(int16_t)];
}

- (void)resetEmulation
{
    dol.reset();
}

- (void)setPauseEmulation:(BOOL)pauseEmulation
{
    [super setPauseEmulation:pauseEmulation];
    if (_booted)
        dol.set_paused(pauseEmulation);
}

- (void)stopEmulation
{
    if (_booted) {
        _booted = NO;
        dol.shutdown();
    }
    [super stopEmulation];
}

#pragma mark - Video / audio

- (OEGameCoreRendering)gameCoreRendering { return OEGameCoreRenderingBitmap; }
- (const void *)getVideoBufferWithHint:(void *)hint { return _video; }
- (OEIntSize)bufferSize { return OEIntSizeMake(VIDEO_W, VIDEO_H); }
- (OEIntRect)screenRect { return _screenRect; }
- (OEIntSize)aspectSize { return _aspectSize; }
- (uint32_t)pixelFormat { return OEPixelFormat_BGRA; }
- (uint32_t)pixelType { return OEPixelType_UNSIGNED_INT_8_8_8_8_REV; }
- (NSTimeInterval)frameInterval { return 60.0; }
- (NSUInteger)channelCount { return 2; }
- (double)audioSampleRate { return _sampleRate; }

#pragma mark - Save states

- (void)saveStateToFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    block(_booted && dol.save_state(fileName.fileSystemRepresentation), nil);
}

- (void)loadStateFromFileAtPath:(NSString *)fileName completionHandler:(void (^)(BOOL, NSError *))block
{
    if (!_booted) {
        block(NO, nil);
    } else if (!dol.is_running()) {
        _pendingStatePath = fileName;       // autoload at startup: Dolphin is still booting
        block(YES, nil);
    } else {
        block(dol.load_state(fileName.fileSystemRepresentation), nil);
    }
}

#pragma mark - Input

static int controlForButton(OEGCButton button)
{
    switch (button) {
    case OEGCButtonUp:    return OE_GC_UP;
    case OEGCButtonDown:  return OE_GC_DOWN;
    case OEGCButtonLeft:  return OE_GC_LEFT;
    case OEGCButtonRight: return OE_GC_RIGHT;
    case OEGCButtonA:     return OE_GC_A;
    case OEGCButtonB:     return OE_GC_B;
    case OEGCButtonX:     return OE_GC_X;
    case OEGCButtonY:     return OE_GC_Y;
    case OEGCButtonZ:     return OE_GC_Z;
    case OEGCButtonStart: return OE_GC_START;
    case OEGCButtonL:     return OE_GC_TRIGGER_L;     // OpenEmu's triggers are digital
    case OEGCButtonR:     return OE_GC_TRIGGER_R;
    default:              return -1;
    }
}

- (oneway void)didPushGCButton:(OEGCButton)button forPlayer:(NSUInteger)player
{
    int control = controlForButton(button);
    if (control >= 0 && player >= 1 && player <= MAX_PORTS)
        dol.set_input((int)player - 1, control, 1.0f);
}

- (oneway void)didReleaseGCButton:(OEGCButton)button forPlayer:(NSUInteger)player
{
    int control = controlForButton(button);
    if (control >= 0 && player >= 1 && player <= MAX_PORTS)
        dol.set_input((int)player - 1, control, 0.0f);
}

- (oneway void)didMoveGCJoystickDirection:(OEGCButton)button withValue:(CGFloat)value forPlayer:(NSUInteger)player
{
    if (player < 1 || player > MAX_PORTS || button < OEGCAnalogUp || button > OEGCAnalogCRight)
        return;
    NSUInteger port = player - 1;
    int index = button - OEGCAnalogUp;          // 0-3 main stick, 4-7 C stick (up, down, left, right)
    _stick[port][index] = (float)value;

    int base = index < 4 ? 0 : 4;
    float x = _stick[port][base + 3] - _stick[port][base + 2];
    float y = _stick[port][base + 0] - _stick[port][base + 1];
    dol.set_input((int)port, base ? OE_GC_C_X : OE_GC_MAIN_X, x);
    dol.set_input((int)port, base ? OE_GC_C_Y : OE_GC_MAIN_Y, y);
}

@end
