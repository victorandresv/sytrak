/*
 Copyright (c) 2025, OpenEmu Team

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

#import <Foundation/Foundation.h>
#import <OpenEmuSystem/OEDiscDescriptor.h>

NS_ASSUME_NONNULL_BEGIN

/// A single-file MAME CHD disc image (.chd). It is a self-contained disc
/// descriptor: it references no other files, so it can be listed in an .m3u.
///
/// Reads are served from the first track of the disc, laid out like a
/// bin file (raw 2352-byte or cooked 2048-byte sectors), so system controllers
/// can inspect it with the same offsets they use for the data track of a .cue.
/// The decoding is done by the shared libchdr module (see /CHD).
@interface OECHDFile : OEDiscDescriptor

/// Number of tracks listed in the CHD's CD-ROM or GD-ROM metadata.
@property (nonatomic, readonly) NSUInteger trackCount;

/// Same layout as -readDataInRange:, but served from the given track (0-based).
/// Empty for audio tracks and for ranges past the end of the track.
- (NSData *)readDataInRange:(NSRange)dataRange ofTrackAtIndex:(NSUInteger)index;

@end

NS_ASSUME_NONNULL_END
