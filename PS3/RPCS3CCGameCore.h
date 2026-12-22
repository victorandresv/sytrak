#import <Cocoa/Cocoa.h>
#import <OpenEmuBase/OEGameCore.h>
#import "../OpenEmu/SystemPlugins/PlayStation3/OEPS3SystemResponderClient.h"

/// PlayStation 3 core: hosts RPCS3 (GPL-2.0) built without its Qt window, libopenemu_rpcs3.dylib, bundled in
/// Frameworks. This class gives it its folder and the PS3 system software, copies each frame into OpenEmu's video
/// buffer, hands over audio and passes on the controllers of up to four players. See PS3/embed/rp_embed.h.
OE_EXPORTED_CLASS
@interface RPCS3CCGameCore : OEGameCore
@end
