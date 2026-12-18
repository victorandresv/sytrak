// Replaces xemu's gloffscreen/sdl.c: OpenGL contexts without any window, so they can be made off the main thread.
#include <epoxy/gl.h>
#include <OpenGL/OpenGL.h>
#include <stdio.h>
#include <stdlib.h>

#include "hw/xbox/nv2a/pgraph/thirdparty/gloffscreen/gloffscreen.h"

struct _GloContext {
    CGLContextObj cgl;
};

static CGLContextObj root; // the first context; every later one shares its objects

GloContext *glo_context_create(void)
{
    const CGLPixelFormatAttribute attributes[] = {
        kCGLPFAOpenGLProfile, (CGLPixelFormatAttribute)kCGLOGLPVersion_GL4_Core,
        kCGLPFAColorSize, (CGLPixelFormatAttribute)24,
        kCGLPFAAlphaSize, (CGLPixelFormatAttribute)8,
        kCGLPFADepthSize, (CGLPixelFormatAttribute)24,
        kCGLPFAStencilSize, (CGLPixelFormatAttribute)8,
        kCGLPFAAccelerated, kCGLPFAAllowOfflineRenderers, (CGLPixelFormatAttribute)0
    };
    CGLPixelFormatObj format = NULL;
    GLint count = 0;
    GloContext *context = calloc(1, sizeof(*context));

    if (!context || CGLChoosePixelFormat(attributes, &format, &count) != kCGLNoError || !format ||
        CGLCreateContext(format, root, &context->cgl) != kCGLNoError) {
        fprintf(stderr, "xemu: could not create an OpenGL 4.1 context\n");
        abort();
    }
    CGLDestroyPixelFormat(format);
    if (!root) {
        root = context->cgl;
    }
    glo_set_current(context);
    return context;
}

void glo_set_current(GloContext *context)
{
    CGLSetCurrentContext(context ? context->cgl : NULL);
}

void glo_context_destroy(GloContext *context)
{
    if (!context) {
        return;
    }
    glo_set_current(NULL);
    if (context->cgl != root) {
        CGLDestroyContext(context->cgl);
    }
    free(context);
}
