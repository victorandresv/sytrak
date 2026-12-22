/*
 Copyright (c) 2012, OpenEmu Team
 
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

#import "OEPS3SystemController.h"

@implementation OEPS3SystemController

// PS3 software is a disc image with PS3_GAME in its root folder, or an executable for the console: plain (.elf) or
// signed (.self). The root folder of a disc stays readable even in an encrypted image.
- (OEFileSupport)canHandleFile:(__kindof OEFile *)file
{
    NSString *extension = file.fileExtension.lowercaseString;
    NSData *head = [file readDataInRange:NSMakeRange(0, 20)];
    const uint8_t *bytes = head.bytes;
    if ([extension isEqualToString:@"self"])
        return head.length >= 4 && !memcmp(bytes, "SCE\0", 4) ? OEFileSupportYes : OEFileSupportNo;
    if ([extension isEqualToString:@"elf"])     // 64 bit, big endian, Cell OS, PowerPC 64
        return head.length >= 20 && !memcmp(bytes, "\x7f" "ELF\x02\x02", 6) && bytes[7] == 0x66 && bytes[19] == 0x15
            ? OEFileSupportYes : OEFileSupportNo;
    if (![extension isEqualToString:@"iso"])
        return OEFileSupportNo;

    NSData *volume = [file readDataInRange:NSMakeRange(0x8000, 190)];     // ISO 9660 primary volume descriptor
    if (volume.length < 190 || memcmp((const uint8_t *)volume.bytes + 1, "CD001", 5))
        return OEFileSupportNo;
    uint32_t rootSector, rootSize;      // both little endian, in the root folder's record
    [volume getBytes:&rootSector range:NSMakeRange(158, 4)];
    [volume getBytes:&rootSize range:NSMakeRange(166, 4)];
    NSData *root = [file readDataInRange:NSMakeRange((NSUInteger)rootSector * 2048, MIN(rootSize, 0x10000u))];
    NSData *name = [@"PS3_GAME" dataUsingEncoding:NSASCIIStringEncoding];
    return [root rangeOfData:name options:0 range:NSMakeRange(0, root.length)].location != NSNotFound
        ? OEFileSupportYes : OEFileSupportNo;
}

@end
