using LibHac.Tools.FsSystem;
using Ryujinx.Common.Configuration;
using Ryujinx.Common.Configuration.Hid;
using Ryujinx.Common.Configuration.Hid.Controller;
using Ryujinx.Common.Configuration.Multiplayer;
using Ryujinx.Common.Logging;
using Ryujinx.Common.Logging.Targets;
using Ryujinx.Cpu;
using Ryujinx.Graphics.GAL;
using Ryujinx.Graphics.GAL.Multithreading;
using Ryujinx.Graphics.Gpu;
using Ryujinx.Graphics.Vulkan;
using Ryujinx.Graphics.Vulkan.MoltenVK;
using Ryujinx.HLE;
using Ryujinx.HLE.HOS;
using Ryujinx.Horizon.Sdk.Account.Types;
using Ryujinx.Horizon.Common;
using Ryujinx.Horizon.Kernel.Memory;
using Ryujinx.Horizon.Sdk.Settings.Types;
using Ryujinx.Horizon.Sdk.Hid.Types;
using Ryujinx.Horizon.Sdk.Hid.Types.Npad;
using Ryujinx.Horizon.Sdk.Hid.Types.SharedMemory.TouchScreen;
using Ryujinx.Horizon.Sdk.Am;
using Ryujinx.Horizon.Sdk.Account.Impl;
using Ryujinx.Horizon.Sdk.Fssrv.Impl;
using Ryujinx.Horizon.Sdk.Ncm.Impl;
using Ryujinx.Horizon.Services.Account;
using Ryujinx.Horizon.Services.AppletManager;
using Ryujinx.Horizon.Services.Hid;
using Ryujinx.Horizon.Services.Ncm;
using Silk.NET.Core.Loader;
using Silk.NET.Vulkan;
using Silk.NET.Vulkan.Extensions.EXT;
using Ryujinx.Common.Utilities;
using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
using System.Threading;

namespace Ryujinx.Embed
{
    /// <summary>Runs one Switch game on its own render thread and hands every finished frame to the host.</summary>
    internal static unsafe class Emulator
    {
        // Frames are delivered as BGRA, top row first: (pixels, width, height, bytesPerRow, user).
        public static delegate* unmanaged[Cdecl]<byte*, int, int, int, nint, void> VideoCallback;
        public static nint VideoUser;

        public static volatile uint Buttons;
        public static float LeftX, LeftY, RightX, RightY;
        public static volatile int TouchDown;
        public static float TouchX, TouchY;

        private static VirtualFileSystem _vfs;
        private static EmbedAudioDriver _audio;
        private static Thread _renderThread;
        private static volatile bool _running;
        private static nint _layer;
        private static bool _touching;

        public static EmbedAudioDriver Audio => _audio;

        public static void Init(string dataDir)
        {
            // The runtime has no entry assembly when it is hosted from native code, and Ryubing reads its version from the entry assembly.
            typeof(Assembly).GetField("s_overriddenEntryAssembly", BindingFlags.NonPublic | BindingFlags.Static)?.SetValue(null, typeof(Emulator).Assembly);

            AppDataManager.Initialize(dataDir);

            Logger.SetEnable(LogLevel.Trace, false);
            Logger.SetEnable(LogLevel.Stub, false);
            Logger.SetEnable(LogLevel.Debug, false);
            Logger.SetEnable(LogLevel.Info, true);
            Logger.SetEnable(LogLevel.Warning, true);
            Logger.SetEnable(LogLevel.Error, true);
            // The log goes to <dataDir>/Logs: the host's own stdout and stderr stay untouched (Ryubing closes its console target on shutdown).
            FileStream logFile = FileLogTarget.PrepareLogFile(Path.Combine(dataDir, "Logs"));
            if (logFile != null)
                Logger.AddTarget(new AsyncLogTargetWrapper(new FileLogTarget("file", logFile), 1000));

            GraphicsConfig.EnableShaderCache = true;
            GraphicsConfig.ResScale = 1;
            GraphicsConfig.MaxAnisotropy = -1;
            GraphicsConfig.EnableMacroHLE = true;

            MVKInitialization.InitializeResolver();

            // Silk.NET looks for the Vulkan loader by name; point it at the MoltenVK that sits next to this assembly.
            string here = Path.GetDirectoryName(typeof(Emulator).Assembly.Location);
            ((DefaultPathResolver)PathResolver.Default).Resolvers.Insert(0, name =>
                name.EndsWith("libvulkan.dylib") || name.EndsWith("libMoltenVK.dylib") ? [Path.Combine(here, "libMoltenVK.dylib")] : []);

            _vfs = VirtualFileSystem.CreateInstance(new ModLoader());
            LibHacHorizonManager.Initialize(_vfs);
            NcmService.InitContentManager(_vfs);
            AccountService.AccountManager = new AccountManager(LibHacHorizonManager.RyujinxClient, null);
            // Upstream bug: Ryubing reads the default user picture from a path that no longer exists, and games that ask for
            // the picture (Super Mario Bros. Wonder) crash. Fill it in, also for profiles already saved without one.
            foreach (var user in AccountService.AccountManager.GetAllUsers())
                if (user.Image == null)
                    AccountService.AccountManager.SetUserImage(user.UserId, Ryujinx.Common.EmbeddedResources.Read("Ryujinx.Horizon/Sdk/Account/Data/DefaultUserImage.jpg"));
            AmService.UserChannelPersistence = new UserChannelPersistence();
        }

        public static void Launch(string path, int width, int height)
        {
            _layer = MetalLayer.Create(width, height);
            nint layer = _layer;

            VulkanRenderer renderer = new(
                Vk.GetApi(),
                (instance, vk) =>
                {
                    if (!vk.TryGetInstanceExtension(instance, out ExtMetalSurface metal))
                        throw new InvalidOperationException("VK_EXT_metal_surface is not available");

                    MetalSurfaceCreateInfoEXT info = new() { SType = StructureType.MetalSurfaceCreateInfoExt, PLayer = (nint*)layer };
                    metal.CreateMetalSurface(instance, &info, null, out SurfaceKHR surface);
                    return surface;
                },
                () => ["VK_KHR_surface", "VK_EXT_metal_surface"],
                string.Empty);

            _audio = new EmbedAudioDriver();

            _ = new Switch(
                new DeviceConfig(
                    MemoryConfiguration.MemoryConfiguration4GiB,
                    MemoryManagerMode.HostMappedUnsafe,
                    true,
                    false,
                    55555,
                    true,
                    IntegrityCheckLevel.ErrorOnInvalid,
                    false,
                    MultiplayerMode.Disabled,
                    string.Empty,
                    "UTC",
                    0,
                    Language.AmericanEnglish,
                    RegionCode.USA,
                    true,
                    0,
                    new DirtyHacks(Array.Empty<ulong>())),
                new HorizonConfig(
                    false,
                    false,
                    "0",
                    string.Empty,
                    false,
                    AspectRatio.Fixed16x9,
                    VSyncMode.Switch,
                    120,
                    TickSource.RealityTickScalar,
                    1f),
                _vfs,
                ((IRenderer)renderer).TryMakeThreaded(BackendThreading.Auto),
                new EmbedHost(),
                _audio);

            Switch device = Switch.Current;

            bool loaded = Path.GetExtension(path).ToLowerInvariant() switch
            {
                ".xci" => device.LoadXci(path),
                ".nsp" or ".pfs0" => device.LoadNsp(path),
                ".nca" => device.LoadNca(path),
                _ => device.LoadProgram(path),
            };

            if (!loaded)
            {
                device.Dispose();
                throw new InvalidOperationException($"Ryubing could not load '{path}'");
            }

            SetupController(device);

            _running = true;
            _renderThread = new Thread(RenderLoop) { Name = "Embed.RenderLoop" };
            _renderThread.Start();
        }

        // One Pro Controller for player 1, fed from SetInput.
        private static void SetupController(Switch device)
        {
            List<InputConfig> configs =
            [
                new StandardControllerInputConfig
                {
                    Version = InputConfig.CurrentVersion,
                    Backend = InputBackendType.GamepadSDL3,
                    Id = "0",
                    ControllerType = ControllerType.ProController,
                    PlayerIndex = Ryujinx.Common.Configuration.Hid.PlayerIndex.Player1,
                },
            ];

            device.RefreshInputConfig = () => HidService.HidImpl.RefreshInputConfig(configs);
            HidService.HidImpl.RefreshInputConfig(configs);
        }

        private static void RenderLoop()
        {
            Switch device = Switch.Current;
            IRenderer renderer = device.Gpu.Renderer;
            using CancellationTokenSource cancel = new();

            renderer.ScreenCaptured += OnFrame;
            renderer.Initialize(GraphicsDebugLevel.None);
            renderer.Window.SetSize(1920, 1080);
            renderer.Window.SetAntiAliasing(AntiAliasing.None);
            renderer.Window.SetScalingFilter(ScalingFilter.Bilinear);

            renderer.RunLoop(() =>
            {
                device.Gpu.SetGpuThread();
                device.Gpu.InitializeShaderCache(cancel.Token);

                while (_running)
                {
                    if (device.WaitFifo())
                        device.ProcessFrame();

                    while (device.ConsumeFrameAvailable())
                    {
                        device.PresentFrame(() => { });
                        renderer.Screenshot(); // asks for a capture of the next presented frame
                    }

                    PumpInput();
                }

                if (renderer is ThreadedRenderer threaded)
                    threaded.FlushThreadedCommands();
            });

            device.DisposeGpu();
        }

        private static AnalogStickState Stick(float x, float y) =>
            new() { X = (int)(Math.Clamp(x, -1f, 1f) * short.MaxValue), Y = (int)(Math.Clamp(y, -1f, 1f) * short.MaxValue) };

        private static void PumpInput()
        {
            // This thread has no guest process of its own: the events a controller update signals belong to hid's.
            // The setting is per thread, so it is made here, on the thread that updates.
            if (HidService.HidProcess == null)
                return;

            Ryujinx.Horizon.Horizon.CurrentProcessBackup = HidService.HidProcess;

            GamepadInput state = new()
            {
                PlayerId = Ryujinx.Horizon.Sdk.Hid.Types.Npad.PlayerIndex.Player1,
                Buttons = (ControllerKeys)Buttons,
                LStick = Stick(LeftX, LeftY),
                RStick = Stick(RightX, RightY),
            };

            state.Buttons |= HidService.HidImpl.UpdateStickButtons(state.LStick, state.RStick);
            HidService.HidImpl.Npads.Update([state]);

            // The touch screen is the 1280x720 handheld screen; (x, y) arrive normalised.
            if (TouchDown != 0)
            {
                TouchPoint point = new()
                {
                    Attribute = _touching ? TouchAttribute.None : TouchAttribute.Start,
                    X = (uint)(Math.Clamp(TouchX, 0f, 1f) * 1280),
                    Y = (uint)(Math.Clamp(TouchY, 0f, 1f) * 720),
                    DiameterX = 10,
                    DiameterY = 10,
                    Angle = 90,
                };
                HidService.HidImpl.Touchscreen.Update(point);
                _touching = true;
            }
            else
            {
                if (_touching)
                    HidService.HidImpl.Touchscreen.Update(new TouchPoint { Attribute = TouchAttribute.End, X = (uint)(TouchX * 1280), Y = (uint)(TouchY * 720), DiameterX = 10, DiameterY = 10, Angle = 90 });

                HidService.HidImpl.Touchscreen.Update();
                _touching = false;
            }
        }

        private static void OnFrame(object sender, ScreenCaptureImageInfo frame)
        {
            if (VideoCallback == null || frame.Data == null)
                return;

            int width = frame.Width, height = frame.Height, stride = width * 4;
            byte[] data = frame.Data;

            // Make every frame BGRA with the top row first, whatever the GPU gave us.
            if (!frame.IsBgra)
            {
                for (int i = 0; i + 3 < data.Length; i += 4)
                    (data[i], data[i + 2]) = (data[i + 2], data[i]);
            }

            if (frame.FlipY)
            {
                byte[] row = new byte[stride];
                for (int top = 0, bottom = height - 1; top < bottom; top++, bottom--)
                {
                    System.Buffer.BlockCopy(data, top * stride, row, 0, stride);
                    System.Buffer.BlockCopy(data, bottom * stride, data, top * stride, stride);
                    System.Buffer.BlockCopy(row, 0, data, bottom * stride, stride);
                }
            }

            fixed (byte* pixels = data)
                VideoCallback(pixels, width, height, stride, VideoUser);
        }

        public static void SetPaused(bool paused) => Switch.Current?.TogglePauseEmulation(paused);

        public static void Shutdown()
        {
            _running = false;
            _renderThread?.Join(5000);
            Switch.Current?.Dispose();
        }
    }
}
