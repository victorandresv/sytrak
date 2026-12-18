using System;
using System.Runtime.InteropServices;

namespace Ryujinx.Embed
{
    /// <summary>A CAMetalLayer that belongs to no window: Vulkan (MoltenVK) presents into it and Ryubing's screen capture reads the frames back.</summary>
    internal static class MetalLayer
    {
        private const string ObjC = "/usr/lib/libobjc.dylib";

        [StructLayout(LayoutKind.Sequential)]
        private struct CGSize { public double Width, Height; }

        [StructLayout(LayoutKind.Sequential)]
        private struct CGRect { public double X, Y, Width, Height; }

        [DllImport(ObjC)] private static extern nint objc_getClass(string name);
        [DllImport(ObjC)] private static extern nint sel_registerName(string name);
        [DllImport(ObjC, EntryPoint = "objc_msgSend")] private static extern nint Send(nint self, nint sel);
        [DllImport(ObjC, EntryPoint = "objc_msgSend")] private static extern void SendSize(nint self, nint sel, CGSize size);
        [DllImport(ObjC, EntryPoint = "objc_msgSend")] private static extern void SendRect(nint self, nint sel, CGRect rect);

        public static nint Create(int width, int height)
        {
            NativeLibrary.Load("/System/Library/Frameworks/QuartzCore.framework/QuartzCore");

            nint layer = Send(Send(objc_getClass("CAMetalLayer"), sel_registerName("alloc")), sel_registerName("init"));
            if (layer == 0)
                throw new InvalidOperationException("CAMetalLayer could not be created");

            // MoltenVK takes the surface size from the layer's bounds, and a layer outside a view has none.
            SendRect(layer, sel_registerName("setBounds:"), new CGRect { Width = width, Height = height });
            SendSize(layer, sel_registerName("setDrawableSize:"), new CGSize { Width = width, Height = height });
            return layer;
        }
    }
}
