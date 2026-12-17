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

#import "OECHDFile.h"
#import "OEDiscDescriptor_Internal.h"
#include "chd.h"
#include "cdrom.h"

// GD-ROM metadata, as written by chdman for Dreamcast discs ('CHGD', and the older 'CHGT').
#define GDROM_TRACK_METADATA_TAG_ 0x43484744
#define GDROM_OLD_METADATA_TAG_   0x43484754
#define GDROM_TRACK_METADATA_FORMAT_ "TRACK:%d TYPE:%s SUBTYPE:%s FRAMES:%d PAD:%d PREGAP:%d PGTYPE:%s PGSUB:%s POSTGAP:%d"

typedef struct {
    UInt32 sectorSize;  // bytes of each frame that belong to the track's data (0 = audio/unknown)
    UInt32 frames;
    UInt64 offset;      // byte offset of the track's first frame in the CHD
} OECHDTrack;

@implementation OECHDFile
{
    chd_file *_chd;
    uint8_t *_hunk;
    UInt32 _hunkBytes;
    int64_t _hunkNumber;
    OECHDTrack *_tracks;
    NSUInteger _trackCount;
    UInt64 _rawBytes;   // a CHD without CD track metadata is a DVD image: one data track of plain 2048-byte sectors
    BOOL _opened;
}

- (BOOL)_setUpFileReferencesWithError:(NSError **)error
{
    // A CHD is self-contained.
    self.referencedFileURLs = @[];
    self.allReferencedFileURLs = @[];
    self.referencedBinaryFileURLs = @[];
    self.dataTrackFileURL = self.fileURL;
    return YES;
}

- (void)dealloc
{
    if (_chd)
        chd_close(_chd);
    free(_hunk);
    free(_tracks);
}

- (BOOL)open
{
    if (_opened)
        return _chd != NULL;

    _opened = YES;

    if (chd_open(self.fileURL.fileSystemRepresentation, CHD_OPEN_READ, NULL, &_chd) != CHDERR_NONE) {
        _chd = NULL;
        return NO;
    }

    const chd_header *header = chd_get_header(_chd);
    _hunkBytes = header->hunkbytes;
    _hunk = malloc(_hunkBytes);
    _hunkNumber = -1;

    // Same metadata the core reads. CD-ROM images have one entry per track ('CHT2'/'CHTR');
    // GD-ROM images ('CHGD'/'CHGT') add a PAD count, and all frames, padding included, are stored.
    static const UInt32 tags[] = { GDROM_TRACK_METADATA_TAG_, GDROM_OLD_METADATA_TAG_, CDROM_TRACK_METADATA2_TAG, CDROM_TRACK_METADATA_TAG };
    char metadata[256];
    UInt32 tag = 0;
    for (size_t t = 0; t < sizeof(tags) / sizeof(tags[0]) && !tag; t++)
        if (chd_get_metadata(_chd, tags[t], 0, metadata, sizeof(metadata), 0, 0, 0) == CHDERR_NONE)
            tag = tags[t];
    if (!tag) {
        _rawBytes = header->logicalbytes;
        return YES;
    }

    UInt64 frameOffset = 0;   // in CHD frames; every track is padded to a multiple of CD_TRACK_PADDING
    for (UInt32 index = 0; chd_get_metadata(_chd, tag, index, metadata, sizeof(metadata), 0, 0, 0) == CHDERR_NONE; index++) {
        int track = 0, frames = 0, pad = 0, pregap = 0, postgap = 0, matched;
        char type[16] = "", subtype[16] = "", pgtype[16] = "", pgsub[16] = "";

        if (tag == CDROM_TRACK_METADATA2_TAG)
            matched = sscanf(metadata, CDROM_TRACK_METADATA2_FORMAT, &track, type, subtype, &frames, &pregap, pgtype, pgsub, &postgap) == 8;
        else if (tag == CDROM_TRACK_METADATA_TAG)
            matched = sscanf(metadata, CDROM_TRACK_METADATA_FORMAT, &track, type, subtype, &frames) == 4;
        else
            matched = sscanf(metadata, GDROM_TRACK_METADATA_FORMAT_, &track, type, subtype, &frames, &pad, &pregap, pgtype, pgsub, &postgap) == 9;
        if (!matched || frames <= 0)
            break;

        OECHDTrack *grown = realloc(_tracks, (_trackCount + 1) * sizeof(OECHDTrack));
        if (!grown)
            break;
        _tracks = grown;

        // A video-type pregap is stored in the CHD file, any other kind is not.
        if (pgtype[0] == 'V')
            frameOffset += pregap;

        OECHDTrack *entry = &_tracks[_trackCount++];
        entry->sectorSize = 0;   // AUDIO or unknown: no data
        if (!strcmp(type, "MODE1_RAW") || !strcmp(type, "MODE2_RAW"))
            entry->sectorSize = 2352;
        else if (!strcmp(type, "MODE1") || !strcmp(type, "MODE2_FORM1"))
            entry->sectorSize = 2048;
        else if (!strcmp(type, "MODE2") || !strcmp(type, "MODE2_FORM_MIX"))
            entry->sectorSize = 2336;
        else if (!strcmp(type, "MODE2_FORM2"))
            entry->sectorSize = 2324;
        entry->frames = (UInt32)frames;
        entry->offset = frameOffset * CD_FRAME_SIZE;

        frameOffset += ((UInt64)frames + CD_TRACK_PADDING - 1) / CD_TRACK_PADDING * CD_TRACK_PADDING;
    }

    return YES;
}

- (NSUInteger)trackCount
{
    if (![self open])
        return 0;
    return _rawBytes ? 1 : _trackCount;
}

- (NSData *)readDataInRange:(NSRange)dataRange
{
    return [self readDataInRange:dataRange ofTrackAtIndex:0];
}

- (NSData *)readDataInRange:(NSRange)dataRange ofTrackAtIndex:(NSUInteger)index
{
    if (![self open])
        return [NSData data];

    if (_rawBytes) {
        // DVD image: the logical bytes are the data, nothing to skip between sectors.
        if (index != 0 || dataRange.location + dataRange.length > _rawBytes)
            return [NSData data];
        NSMutableData *raw = [NSMutableData dataWithCapacity:dataRange.length];
        for (UInt64 position = dataRange.location, end = position + dataRange.length; position < end;) {
            int64_t hunkNumber = (int64_t)(position / _hunkBytes);
            if (hunkNumber != _hunkNumber) {
                if (chd_read(_chd, (UInt32)hunkNumber, _hunk) != CHDERR_NONE)
                    return [NSData data];
                _hunkNumber = hunkNumber;
            }
            UInt64 count = MIN(end - position, (UInt64)(_hunkBytes - position % _hunkBytes));
            [raw appendBytes:_hunk + position % _hunkBytes length:(NSUInteger)count];
            position += count;
        }
        return raw;
    }

    if (index >= _trackCount || _tracks[index].sectorSize == 0)
        return [NSData data];

    const OECHDTrack track = _tracks[index];
    const UInt32 sectorSize = track.sectorSize;

    NSMutableData *result = [NSMutableData dataWithCapacity:dataRange.length];
    UInt64 position = dataRange.location;
    UInt64 end = position + dataRange.length;

    while (position < end) {
        UInt64 sector = position / sectorSize;
        UInt32 within = (UInt32)(position % sectorSize);
        if (sector >= track.frames)
            return [NSData data];

        UInt64 fileOffset = track.offset + sector * CD_FRAME_SIZE + within;
        int64_t hunkNumber = (int64_t)(fileOffset / _hunkBytes);
        if (hunkNumber != _hunkNumber) {
            if (chd_read(_chd, (UInt32)hunkNumber, _hunk) != CHDERR_NONE)
                return [NSData data];
            _hunkNumber = hunkNumber;
        }

        UInt64 count = MIN(end - position, (UInt64)(sectorSize - within));
        [result appendBytes:_hunk + (fileOffset % _hunkBytes) length:(NSUInteger)count];
        position += count;
    }

    return result;
}

@end
