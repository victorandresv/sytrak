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

#import <Foundation/Foundation.h>

@protocol OESystemResponderClient;

typedef enum _OEX360Button
{
    OEX360ButtonUp,
    OEX360ButtonDown,
    OEX360ButtonLeft,
    OEX360ButtonRight,
    OEX360ButtonA,
    OEX360ButtonB,
    OEX360ButtonX,
    OEX360ButtonY,
    OEX360ButtonLB,
    OEX360ButtonRB,
    OEX360ButtonStickL,
    OEX360ButtonStickR,
    OEX360ButtonStart,
    OEX360ButtonBack,
    OEX360LeftTrigger,
    OEX360RightTrigger,
    OEX360LeftAnalogUp,
    OEX360LeftAnalogDown,
    OEX360LeftAnalogLeft,
    OEX360LeftAnalogRight,
    OEX360RightAnalogUp,
    OEX360RightAnalogDown,
    OEX360RightAnalogLeft,
    OEX360RightAnalogRight,
    OEX360ButtonCount
} OEX360Button;

@protocol OEX360SystemResponderClient <OESystemResponderClient, NSObject>

// The sticks' directions and the triggers, from 0 to 1.
- (oneway void)didMoveX360Analog:(OEX360Button)button withValue:(CGFloat)value forPlayer:(NSUInteger)player;
- (oneway void)didPushX360Button:(OEX360Button)button forPlayer:(NSUInteger)player;
- (oneway void)didReleaseX360Button:(OEX360Button)button forPlayer:(NSUInteger)player;

@end
