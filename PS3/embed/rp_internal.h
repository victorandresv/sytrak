#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// An object with a CAMetalLayer as its `layer`, which is all the Vulkan surface
// asks of the NSView it expects.
void* rp_create_layer_host(int width, int height);
void rp_destroy_layer_host(void* host);

// The name Vulkan also reports for the GPU
const char* rp_gpu_name(void);

#ifdef __cplusplus
}
#endif
