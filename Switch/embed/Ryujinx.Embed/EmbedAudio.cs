using Ryujinx.Audio.Backends.Common;
using Ryujinx.Audio;
using Ryujinx.Audio.Common;
using Ryujinx.Audio.Integration;
using Ryujinx.Memory;
using System;
using System.Collections.Concurrent;
using System.Threading;

namespace Ryujinx.Embed
{
    /// <summary>
    /// Audio output that plays nowhere: the Switch's audio renderer writes into a ring, and the host pulls PCM out of it.
    /// The host has to keep pulling, because the emulated audio renderer only moves on once its buffers have been consumed.
    /// </summary>
    internal sealed class EmbedAudioDriver : IHardwareDeviceDriver
    {
        private readonly ManualResetEvent _updateRequired = new(false);
        private readonly ManualResetEvent _pause = new(true);
        private EmbedAudioSession _main;

        public float Volume { get; set; } = 1f;
        public static bool IsSupported => true;

        public uint Rate => _main?.RequestedSampleRate ?? 0;
        public uint Channels => _main?.RequestedChannelCount ?? 0;
        public int BytesPerSample => _main == null ? 0 : BackendHelper.GetSampleSize(_main.RequestedSampleFormat);

        public IHardwareDeviceSession OpenDeviceSession(IHardwareDeviceDriver.Direction direction, IVirtualMemoryManager memoryManager, SampleFormat sampleFormat, uint sampleRate, uint channelCount)
        {
            if (direction != IHardwareDeviceDriver.Direction.Output)
                throw new NotImplementedException("Audio input is not supported");

            EmbedAudioSession session = new(this, memoryManager, sampleFormat, sampleRate == 0 ? Constants.TargetSampleRate : sampleRate, channelCount == 0 ? 2 : channelCount);
            _main ??= session; // the game's main output is the first one it opens
            return session;
        }

        /// <summary>Fills dst with up to maxBytes of PCM from the main session; returns the byte count (0 when nothing is queued).</summary>
        public int Pull(Span<byte> dst) => _main?.Pull(dst) ?? 0;

        public ManualResetEvent GetUpdateRequiredEvent() => _updateRequired;
        public ManualResetEvent GetPauseEvent() => _pause;
        public bool SupportsDirection(IHardwareDeviceDriver.Direction direction) => direction == IHardwareDeviceDriver.Direction.Output;
        public bool SupportsSampleRate(uint sampleRate) => true;
        public bool SupportsSampleFormat(SampleFormat sampleFormat) => sampleFormat != SampleFormat.PcmInt24;
        // No 5.1: Ryubing then downmixes to stereo itself, which is what the host plays.
        public bool SupportsChannelCount(uint channelCount) => channelCount is 1 or 2;

        internal void Unregister(EmbedAudioSession session)
        {
            if (_main == session)
                _main = null;
        }

        public void Dispose()
        {
            _updateRequired.Dispose();
            _pause.Dispose();
        }
    }

    internal sealed class EmbedAudioSession : HardwareDeviceSessionOutputBase
    {
        private sealed class Queued
        {
            public ulong Id;
            public ulong Samples;
            public ulong Played;
        }

        private readonly EmbedAudioDriver _driver;
        private readonly ConcurrentQueue<Queued> _queue = new();
        private readonly DynamicRingBuffer _ring = new();
        private readonly int _bytesPerFrame;
        private ulong _playedSamples;
        private bool _started;
        private float _volume = 1f;

        public EmbedAudioSession(EmbedAudioDriver driver, IVirtualMemoryManager memoryManager, SampleFormat format, uint rate, uint channels)
            : base(memoryManager, format, rate, channels)
        {
            _driver = driver;
            _bytesPerFrame = BackendHelper.GetSampleSize(format) * (int)channels;
        }

        public int Pull(Span<byte> dst)
        {
            if (!_started)
                return 0;

            int frames = Math.Min(_ring.Length / _bytesPerFrame, dst.Length / _bytesPerFrame);
            if (frames == 0)
                return 0;

            int bytes = frames * _bytesPerFrame;
            _ring.Read(dst[..bytes], 0, bytes);

            // Tell the emulated audio renderer which of its buffers have now been played.
            ulong left = GetSampleCount(bytes);
            bool released = false;

            while (left > 0 && _queue.TryPeek(out Queued buffer))
            {
                ulong step = Math.Min(buffer.Samples - buffer.Played, left);
                buffer.Played += step;
                left -= step;
                Interlocked.Add(ref _playedSamples, step);

                if (buffer.Played == buffer.Samples)
                {
                    _queue.TryDequeue(out _);
                    released = true;
                }
            }

            if (released)
                _driver.GetUpdateRequiredEvent().Set();

            return bytes;
        }

        public override void QueueBuffer(AudioBuffer buffer)
        {
            if (buffer.Data == null)
            {
                Interlocked.Add(ref _playedSamples, GetSampleCount(buffer));
                _driver.GetUpdateRequiredEvent().Set();
                return;
            }

            // Listed before its samples are readable: Pull must never hand out samples it cannot account to a buffer, or the
            // emulated audio renderer waits for a buffer that never completes.
            _queue.Enqueue(new Queued { Id = buffer.DataPointer, Samples = GetSampleCount(buffer) });
            _ring.Write(buffer.Data, 0, buffer.Data.Length);
        }

        public override bool WasBufferFullyConsumed(AudioBuffer buffer) => !_queue.TryPeek(out Queued first) || first.Id != buffer.DataPointer;
        public override ulong GetPlayedSampleCount() => Interlocked.Read(ref _playedSamples);
        public override float GetVolume() => _volume;
        public override void SetVolume(float volume) => _volume = volume;
        public override void Start() => _started = true;
        public override void Stop() => _started = false;
        public override void PrepareToClose() { }
        public override void Dispose() => _driver.Unregister(this);
    }
}
