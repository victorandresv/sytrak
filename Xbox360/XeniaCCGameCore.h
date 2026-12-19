#import <Cocoa/Cocoa.h>
#import <OpenEmuBase/OEGameCore.h>
#import "../OpenEmu/SystemPlugins/Xbox360/OEX360SystemResponderClient.h"

/// Xbox 360 core: hosts Xenia Edge (BSD-3-Clause) built without its window, libxenia_embed.dylib, bundled in Frameworks.
/// This class gives it its folder, copies each frame into OpenEmu's video buffer, hands over audio and passes on the
/// controllers of up to four players. See Xbox360/embed/xe_embed.h for the engine's side.
OE_EXPORTED_CLASS
@interface XeniaCCGameCore : OEGameCore
@end
