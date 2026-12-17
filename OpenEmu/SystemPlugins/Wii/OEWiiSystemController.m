/*
 Copyright (c) 2015, OpenEmu Team
 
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

#import "OEWiiSystemController.h"

// GameCube and Wii discs share extensions (iso, rvz, gcz, ciso), so the system is told from the header:
// Wii magic 0x5D1C9EA3 at 0x18, GameCube magic 0xC2339F3D at 0x1C. Compressed formats keep the
// disc type (RVZ/WIA) or a platform flag (GCZ) in their own header, so nothing has to be decompressed.
typedef NS_ENUM(NSInteger, OEWiiDiscKind) { OEWiiDiscUnknown, OEWiiDiscGameCube, OEWiiDiscWii };

static uint32_t readUInt32(OEFile *file, NSUInteger offset, BOOL bigEndian)
{
    NSData *data = [file readDataInRange:NSMakeRange(offset, 4)];
    if (data.length < 4)
        return 0;
    const uint8_t *b = data.bytes;
    return bigEndian ? (uint32_t)b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3]
                     : (uint32_t)b[3] << 24 | b[2] << 16 | b[1] << 8 | b[0];
}

static OEWiiDiscKind discKind(OEFile *file)
{
    NSString *ext = file.fileExtension.lowercaseString;
    if ([ext isEqualToString:@"wbfs"])
        return OEWiiDiscWii;
    if ([ext isEqualToString:@"gcz"])
        return readUInt32(file, 4, NO) == 1 ? OEWiiDiscWii : OEWiiDiscGameCube;
    if ([ext isEqualToString:@"rvz"] || [ext isEqualToString:@"wia"]) {
        switch (readUInt32(file, 0x48, YES)) {
        case 1:  return OEWiiDiscGameCube;
        case 2:  return OEWiiDiscWii;
        default: return OEWiiDiscUnknown;
        }
    }
    NSUInteger base = [ext isEqualToString:@"ciso"] ? 0x8000 : 0;
    if (readUInt32(file, base + 0x18, YES) == 0x5D1C9EA3)
        return OEWiiDiscWii;
    if (readUInt32(file, base + 0x1C, YES) == 0xC2339F3D)
        return OEWiiDiscGameCube;
    return OEWiiDiscUnknown;
}

@implementation OEWiiSystemController

- (OEFileSupport)canHandleFile:(__kindof OEFile *)file
{
    return discKind(file) == OEWiiDiscWii ? OEFileSupportYes : OEFileSupportNo;
}

// The 6-character game ID, wherever the container keeps the disc header.
- (NSString *)serialLookupForFile:(__kindof OEFile *)file
{
    NSString *ext = file.fileExtension.lowercaseString;
    NSUInteger offset = 0;
    if ([ext isEqualToString:@"ciso"])
        offset = 0x8000;
    else if ([ext isEqualToString:@"rvz"] || [ext isEqualToString:@"wia"])
        offset = 0x58;
    else if ([ext isEqualToString:@"wbfs"])
        offset = 0x200;
    else if ([ext isEqualToString:@"gcz"])
        return nil;
    return [file readASCIIStringInRange:NSMakeRange(offset, 6)];
}

@end
