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

#import "OEX360SystemController.h"

@implementation OEX360SystemController

// An Xbox 360 disc and an original Xbox disc share their file system; the executable in the root folder tells them
// apart. The game partition starts the file in a rebuilt image, and further in on a full disc dump (XGD2, XGD3).
- (OEFileSupport)canHandleFile:(__kindof OEFile *)file
{
    NSString *extension = file.fileExtension.lowercaseString;
    if ([extension isEqualToString:@"xex"])
        return [[file readASCIIStringInRange:NSMakeRange(0, 4)] isEqualToString:@"XEX2"] ? OEFileSupportYes : OEFileSupportNo;
    if ([extension isEqualToString:@"zar"])
        return OEFileSupportYes;

    for (NSNumber *offset in @[@0, @0xFB20, @0x20600, @0x2080000, @0xFD90000]) {
        NSUInteger partition = offset.unsignedIntegerValue;
        NSData *volume = [file readDataInRange:NSMakeRange(partition + 0x10000, 28)];
        if (volume.length < 28 || memcmp(volume.bytes, "MICROSOFT*XBOX*MEDIA", 20))
            continue;
        uint32_t rootSector, rootSize;
        [volume getBytes:&rootSector range:NSMakeRange(20, 4)];
        [volume getBytes:&rootSize range:NSMakeRange(24, 4)];
        NSData *root = [file readDataInRange:NSMakeRange(partition + (NSUInteger)rootSector * 2048, MIN(rootSize, 0x10000u))];
        NSString *names = [[NSString alloc] initWithData:root encoding:NSISOLatin1StringEncoding];
        return [names rangeOfString:@"default.xex" options:NSCaseInsensitiveSearch].location != NSNotFound
            ? OEFileSupportYes : OEFileSupportNo;
    }
    return OEFileSupportNo;
}

@end
