using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;

namespace Ryujinx.Embed
{
    /// <summary>
    /// The C ABI of the embed library. switch_embed.c finds these by name through hostfxr and re-exports them as ryu_embed_*.
    /// Every function returns 0 on success and -1 on failure; the reason is in LastError.
    /// </summary>
    public static unsafe class Exports
    {
        private static nint _lastError;

        private static int Fail(Exception e)
        {
            if (_lastError != 0)
                Marshal.FreeCoTaskMem(_lastError);

            _lastError = Marshal.StringToCoTaskMemUTF8(e.ToString());
            return -1;
        }

        [UnmanagedCallersOnly(EntryPoint = "Init", CallConvs = [typeof(CallConvCdecl)])]
        public static int Init(byte* dataDir)
        {
            try { Emulator.Init(Marshal.PtrToStringUTF8((nint)dataDir)); return 0; }
            catch (Exception e) { return Fail(e); }
        }

        [UnmanagedCallersOnly(EntryPoint = "SetVideoCallback", CallConvs = [typeof(CallConvCdecl)])]
        public static void SetVideoCallback(nint callback, nint user)
        {
            Emulator.VideoUser = user;
            Emulator.VideoCallback = (delegate* unmanaged[Cdecl]<byte*, int, int, int, nint, void>)callback;
        }

        [UnmanagedCallersOnly(EntryPoint = "Launch", CallConvs = [typeof(CallConvCdecl)])]
        public static int Launch(byte* path, int width, int height)
        {
            try { Emulator.Launch(Marshal.PtrToStringUTF8((nint)path), width, height); return 0; }
            catch (Exception e) { return Fail(e); }
        }

        [UnmanagedCallersOnly(EntryPoint = "ReadAudio", CallConvs = [typeof(CallConvCdecl)])]
        public static int ReadAudio(byte* dst, int maxBytes) =>
            Emulator.Audio?.Pull(new Span<byte>(dst, maxBytes)) ?? 0;

        [UnmanagedCallersOnly(EntryPoint = "AudioFormat", CallConvs = [typeof(CallConvCdecl)])]
        public static void AudioFormat(int* rate, int* channels, int* bytesPerSample)
        {
            *rate = (int)(Emulator.Audio?.Rate ?? 0);
            *channels = (int)(Emulator.Audio?.Channels ?? 0);
            *bytesPerSample = Emulator.Audio?.BytesPerSample ?? 0;
        }

        // buttons: the ControllerKeys bit mask; sticks run from -1 to 1 with +Y up.
        [UnmanagedCallersOnly(EntryPoint = "SetInput", CallConvs = [typeof(CallConvCdecl)])]
        public static void SetInput(uint buttons, float leftX, float leftY, float rightX, float rightY)
        {
            Emulator.Buttons = buttons;
            Emulator.LeftX = leftX; Emulator.LeftY = leftY;
            Emulator.RightX = rightX; Emulator.RightY = rightY;
        }

        [UnmanagedCallersOnly(EntryPoint = "SetTouch", CallConvs = [typeof(CallConvCdecl)])]
        public static void SetTouch(int down, float x, float y)
        {
            Emulator.TouchX = x; Emulator.TouchY = y; Emulator.TouchDown = down;
        }

        [UnmanagedCallersOnly(EntryPoint = "SetPaused", CallConvs = [typeof(CallConvCdecl)])]
        public static void SetPaused(int paused) => Emulator.SetPaused(paused != 0);

        [UnmanagedCallersOnly(EntryPoint = "LastError", CallConvs = [typeof(CallConvCdecl)])]
        public static nint LastError() => _lastError;

        [UnmanagedCallersOnly(EntryPoint = "Shutdown", CallConvs = [typeof(CallConvCdecl)])]
        public static void Shutdown()
        {
            try { Emulator.Shutdown(); } catch (Exception e) { Fail(e); }
        }
    }
}
