#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>

#include "rp_internal.h"

@interface RPLayerHost : NSObject
@property (nonatomic, strong) CAMetalLayer* layer;
@end

@implementation RPLayerHost
@end

const char* rp_gpu_name(void)
{
	static NSString* name = MTLCreateSystemDefaultDevice().name;
	return name.UTF8String;
}

void* rp_create_layer_host(int width, int height)
{
	RPLayerHost* host = [RPLayerHost new];
	host.layer = [CAMetalLayer layer];
	host.layer.device = MTLCreateSystemDefaultDevice();
	// Vulkan takes the surface size from the bounds, which no window will set
	host.layer.bounds = CGRectMake(0, 0, width, height);
	host.layer.contentsScale = 1;
	host.layer.drawableSize = CGSizeMake(width, height);
	return (__bridge_retained void*)host;
}

void rp_destroy_layer_host(void* host)
{
	if (host)
	{
		CFRelease(host);
	}
}
