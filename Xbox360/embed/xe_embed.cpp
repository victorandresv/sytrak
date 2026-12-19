// OpenEmuCC: Xenia Edge without its GUI. See xe_embed.h. Video, audio and input
// go through the host; everything else is the emulator as xenia_main.cc runs it.
#include "xe_embed.h"

#include <algorithm>
#include <chrono>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <filesystem>
#include <future>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <unistd.h>

#include "xenia/apu/audio_driver.h"
#include "xenia/apu/audio_system.h"
#include "xenia/apu/conversion.h"
#include "xenia/base/cvar.h"
#include "xenia/base/logging.h"
#include "xenia/base/platform.h"
#include "xenia/base/threading.h"
#include "xenia/config.h"
#include "xenia/emulator.h"
#include "xenia/gpu/metal/metal_graphics_system.h"
#include "xenia/hid/input.h"
#include "xenia/hid/input_driver.h"
#include "xenia/kernel/kernel_state.h"
#include "xenia/kernel/xam/profile_manager.h"
#include "xenia/kernel/xam/xam_state.h"
#include "xenia/ui/metal/metal_presenter.h"

DECLARE_path(log_file);
DECLARE_bool(metal_presenter_force_10bpc);

using namespace xe;
using namespace xe::hid;

namespace {

std::string g_error;
std::filesystem::path g_root;
std::unique_ptr<Emulator> g_emulator;

// ---------------------------------------------------------------- video ----

std::mutex g_video_mutex;
xe_embed_video_cb g_video_cb = nullptr;
void* g_video_user = nullptr;

std::mutex g_pause_mutex;
std::condition_variable g_pause_cv;
std::atomic<bool> g_paused{false};

// Every 10 s of play, what reached the screen: the average rate and the longest
// wait for a frame, which is what a stutter is. Called from one queue only.
void LogFrameRate() {
  using Clock = std::chrono::steady_clock;
  static Clock::time_point start = Clock::now(), last = start;
  static uint32_t count = 0;
  static double worst = 0;
  const auto now = Clock::now();
  worst = std::max(worst, std::chrono::duration<double>(now - last).count());
  last = now;
  ++count;
  const double span = std::chrono::duration<double>(now - start).count();
  if (span >= 10) {
    XELOGI("OpenEmuCC: {:.1f} frames/s, longest wait {:.0f} ms", count / span,
           worst * 1000);
    start = now;
    count = 0;
    worst = 0;
  }
}

void FrameSink(const void* pixels, uint32_t width, uint32_t height,
               uint32_t stride) {
  LogFrameRate();
  std::lock_guard<std::mutex> lock(g_video_mutex);
  if (g_video_cb) {
    g_video_cb(pixels, int(width), int(height), int(stride), g_video_user);
  }
}

// Runs on the GPU command thread before a frame is handed over: holding it here
// stops the game, which waits for its swaps.
void FrameGate() {
  if (!g_paused.load()) {
    return;
  }
  std::unique_lock<std::mutex> lock(g_pause_mutex);
  g_pause_cv.wait(lock, [] { return !g_paused.load(); });
}

// ---------------------------------------------------------------- audio ----

constexpr uint32_t kRate = 48000;

class Driver;
std::mutex g_audio_mutex;
std::vector<Driver*> g_drivers;  // one per guest client, mixed together

class Driver final : public apu::AudioDriver {
 public:
  Driver(threading::Semaphore* semaphore, uint32_t frequency, uint32_t channels,
         bool big_endian_planar)
      : semaphore_(semaphore),
        frequency_(frequency ? frequency : kRate),
        channels_(channels ? channels : 2),
        planar_(big_endian_planar) {}

  bool Initialize() override {
    std::lock_guard<std::mutex> lock(g_audio_mutex);
    g_drivers.push_back(this);
    return true;
  }

  void Shutdown() override {
    std::lock_guard<std::mutex> lock(g_audio_mutex);
    std::erase(g_drivers, this);
  }

  void SubmitFrame(float* samples) override {
    // Same frame sizes as the SDL driver: 6x256 or 2x768.
    const size_t count = channels_ == 6 ? 256 : 768;
    std::vector<float> stereo(count * 2);
    if (planar_ && channels_ == 6) {
      apu::conversion::sequential_6_BE_to_interleaved_2_LE(stereo.data(),
                                                           samples, count);
    } else {
      for (size_t i = 0; i < count; ++i) {
        stereo[i * 2] = samples[i * channels_];
        stereo[i * 2 + 1] = samples[i * channels_ + (channels_ > 1 ? 1 : 0)];
      }
    }
    if (frequency_ != kRate) {  // only the console's music player does this
      std::vector<float> resampled(count * kRate / frequency_ * 2);
      for (size_t i = 0; i < resampled.size() / 2; ++i) {
        const size_t from = std::min(count - 1, i * frequency_ / kRate);
        resampled[i * 2] = stereo[from * 2];
        resampled[i * 2 + 1] = stereo[from * 2 + 1];
      }
      stereo.swap(resampled);
    }
    std::lock_guard<std::mutex> lock(g_audio_mutex);
    queue_.push_back(std::move(stereo));
  }

  void SetVolume(float volume) override { volume_ = volume; }

  // Adds up to `frames` frames into `out`. g_audio_mutex is held.
  size_t Mix(float* out, size_t frames) {
    size_t done = 0;
    while (done < frames && !queue_.empty()) {
      const std::vector<float>& front = queue_.front();
      const size_t take = std::min(frames - done, front.size() / 2 - offset_);
      for (size_t i = 0; i < take * 2; ++i) {
        out[done * 2 + i] += front[offset_ * 2 + i] * volume_;
      }
      done += take;
      offset_ += take;
      if (offset_ == front.size() / 2) {
        queue_.pop_front();
        offset_ = 0;
        semaphore_->Release(1, nullptr);  // asks the game for the next one
      }
    }
    return done;
  }

 private:
  threading::Semaphore* semaphore_;
  uint32_t frequency_;
  uint32_t channels_;
  bool planar_;
  float volume_ = 1.0f;
  std::deque<std::vector<float>> queue_;
  size_t offset_ = 0;
};

class Audio final : public apu::AudioSystem {
 public:
  explicit Audio(cpu::Processor* processor) : AudioSystem(processor) {}
  std::string name() const override { return "openemu"; }

  apu::AudioDriver* CreateDriver(threading::Semaphore* semaphore,
                                 uint32_t frequency, uint32_t channels,
                                 bool need_format_conversion) override {
    return new Driver(semaphore, frequency, channels, need_format_conversion);
  }

 protected:
  X_STATUS CreateDriver(size_t index, threading::Semaphore* semaphore,
                        apu::AudioDriver** out_driver) override {
    auto driver = std::make_unique<Driver>(semaphore, kRate, 6, true);
    driver->Initialize();
    *out_driver = driver.release();
    return X_STATUS_SUCCESS;
  }
};

// ---------------------------------------------------------------- input ----

struct Pad {
  bool active = false;
  X_INPUT_GAMEPAD state = {};
  uint32_t packet = 0;
  uint32_t keys_down = 0;  // what GetKeystroke has reported as held
};

std::mutex g_pad_mutex;
Pad g_pads[XE_EMBED_PLAYERS];

// Button bits (plus the two triggers as bits 16/17) and their virtual keys.
constexpr struct {
  uint32_t bit;
  uint16_t key;
} kKeys[] = {
    {XE_BTN_A, 0x5800},     {XE_BTN_B, 0x5801},    {XE_BTN_X, 0x5802},
    {XE_BTN_Y, 0x5803},     {XE_BTN_RB, 0x5804},   {XE_BTN_LB, 0x5805},
    {0x10000, 0x5806},      {0x20000, 0x5807},     {XE_BTN_UP, 0x5810},
    {XE_BTN_DOWN, 0x5811},  {XE_BTN_LEFT, 0x5812}, {XE_BTN_RIGHT, 0x5813},
    {XE_BTN_START, 0x5814}, {XE_BTN_BACK, 0x5815}, {XE_BTN_LS, 0x5816},
    {XE_BTN_RS, 0x5817},
};

class Input final : public InputDriver {
 public:
  Input() : InputDriver(nullptr, 0) {}

  X_STATUS Setup() override { return X_STATUS_SUCCESS; }

  X_RESULT GetCapabilities(uint32_t user_index, uint32_t flags,
                           X_INPUT_CAPABILITIES* out_caps) override {
    std::lock_guard<std::mutex> lock(g_pad_mutex);
    if (user_index >= XE_EMBED_PLAYERS || !g_pads[user_index].active) {
      return X_ERROR_DEVICE_NOT_CONNECTED;
    }
    std::memset(out_caps, 0, sizeof(*out_caps));
    out_caps->type = 0x01;      // gamepad
    out_caps->sub_type = 0x01;  // standard
    out_caps->gamepad.buttons = 0xF7FF;
    out_caps->gamepad.left_trigger = 0xFF;
    out_caps->gamepad.right_trigger = 0xFF;
    out_caps->gamepad.thumb_lx = int16_t(0x7FFF);
    out_caps->gamepad.thumb_ly = int16_t(0x7FFF);
    out_caps->gamepad.thumb_rx = int16_t(0x7FFF);
    out_caps->gamepad.thumb_ry = int16_t(0x7FFF);
    return X_ERROR_SUCCESS;
  }

  X_RESULT GetState(uint32_t user_index, X_INPUT_STATE* out_state) override {
    std::lock_guard<std::mutex> lock(g_pad_mutex);
    if (user_index >= XE_EMBED_PLAYERS || !g_pads[user_index].active) {
      return X_ERROR_DEVICE_NOT_CONNECTED;
    }
    out_state->packet_number = g_pads[user_index].packet;
    out_state->gamepad = g_pads[user_index].state;
    return X_ERROR_SUCCESS;
  }

  X_RESULT SetState(uint32_t user_index,
                    X_INPUT_VIBRATION* vibration) override {
    std::lock_guard<std::mutex> lock(g_pad_mutex);
    return user_index < XE_EMBED_PLAYERS && g_pads[user_index].active
               ? X_ERROR_SUCCESS
               : X_ERROR_DEVICE_NOT_CONNECTED;
  }

  X_RESULT GetKeystroke(uint32_t user_index, uint32_t flags,
                        X_INPUT_KEYSTROKE* out_keystroke) override {
    std::lock_guard<std::mutex> lock(g_pad_mutex);
    const uint32_t first = user_index < XE_EMBED_PLAYERS ? user_index : 0;
    const uint32_t last =
        user_index < XE_EMBED_PLAYERS ? user_index + 1 : XE_EMBED_PLAYERS;
    for (uint32_t i = first; i < last; ++i) {
      Pad& pad = g_pads[i];
      if (!pad.active) {
        continue;
      }
      uint32_t held = uint16_t(pad.state.buttons);
      held |= pad.state.left_trigger > 30 ? 0x10000 : 0;
      held |= pad.state.right_trigger > 30 ? 0x20000 : 0;
      for (const auto& entry : kKeys) {
        if (!((held ^ pad.keys_down) & entry.bit)) {
          continue;
        }
        pad.keys_down ^= entry.bit;
        std::memset(out_keystroke, 0, sizeof(*out_keystroke));
        out_keystroke->virtual_key = entry.key;
        out_keystroke->flags = (held & entry.bit) ? 1 : 2;  // down : up
        out_keystroke->user_index = uint8_t(i);
        return X_ERROR_SUCCESS;
      }
    }
    return X_ERROR_EMPTY;
  }

  InputType GetInputType() const override { return InputType::Controller; }

  // All four are bound up front; players 2 to 4 appear on their first input.
  std::vector<InputDeviceInfo> EnumerateDevices() override {
    std::vector<InputDeviceInfo> devices;
    for (uint8_t i = 0; i < XE_EMBED_PLAYERS; ++i) {
      InputDeviceInfo info;
      info.driver_slot = i;
      info.stable_id = "openemu-" + std::to_string(i);
      info.display_name = "OpenEmu " + std::to_string(i + 1);
      info.preferred_slot = int8_t(i);
      devices.push_back(info);
    }
    return devices;
  }
};

// ------------------------------------------------------------- emulator ----

// A console always has a signed-in profile to save games under.
void SignIn() {
  auto* profiles =
      g_emulator->kernel_state()->xam_state()->profile_manager();
  if (profiles->IsAnyProfileSignedIn()) {
    return;
  }
  if (!profiles->GetAccountCount()) {
    profiles->CreateProfile("Player", true);
  } else {
    profiles->Login(profiles->GetAccounts()->begin()->first, 0);
  }
}

std::string Start(const std::filesystem::path& path) {
  g_emulator = std::make_unique<Emulator>("", g_root, g_root / "content",
                                          g_root / "cache_host");
  X_STATUS status = g_emulator->Setup(
      nullptr, nullptr, true,
      [](cpu::Processor* processor) -> std::unique_ptr<apu::AudioSystem> {
        return std::make_unique<Audio>(processor);
      },
      []() -> std::unique_ptr<gpu::GraphicsSystem> {
        return std::make_unique<gpu::metal::MetalGraphicsSystem>();
      },
      [](ui::Window*) {
        std::vector<std::unique_ptr<InputDriver>> drivers;
        drivers.push_back(std::make_unique<Input>());
        return drivers;
      });
  if (XFAILED(status)) {
    return fmt::format("Xenia could not start (status {:08X}).", status);
  }
  g_emulator->MountStandardDrives();
  SignIn();

  config::LoadGameConfigForFile(path);
  status = g_emulator->SetupSubsystems();
  if (XFAILED(status)) {
    return fmt::format("Xenia could not start graphics or audio ({:08X}).",
                       status);
  }
  status = g_emulator->LaunchPath(path);
  if (XFAILED(status)) {
    return fmt::format("Xenia could not open this game ({:08X}).", status);
  }
  return "";
}

}  // namespace

// ------------------------------------------------------------------ API ----

int xe_embed_init(const char* storageDir) {
  if (!g_root.empty()) {
    g_error = "Xenia is already running in this process.";
    return 1;
  }
  std::error_code ec;
  g_root = std::filesystem::absolute(storageDir);
  std::filesystem::create_directories(g_root / "logs", ec);
  if (ec) {
    g_error = "Cannot create the Xbox 360 folder: " + ec.message();
    return 1;
  }
  // Xenia's default is beside the executable, inside the signed helper app.
  cvars::log_file = g_root / "logs" / "xenia.log";
  InitializeLogging("xenia");
  config::SetupConfig(g_root);
  // The frames handed to the host are 8 bits per channel.
  cvars::metal_presenter_force_10bpc = false;
  g_pads[0].active = true;  // controller 1 is always plugged in
#if XE_ARCH_ARM64
  arm64::InitFeatureFlags();
#endif
  ui::metal::MetalPresenter::SetFrameSink(FrameSink, FrameGate);
  return 0;
}

void xe_embed_set_video_callback(xe_embed_video_cb cb, void* user) {
  std::lock_guard<std::mutex> lock(g_video_mutex);
  g_video_cb = cb;
  g_video_user = user;
}

// The guest file system compares names byte by byte, so take the name as the
// disk lists it: macOS hands paths over with their accents decomposed.
static std::filesystem::path AsListed(const std::filesystem::path& path) {
  std::error_code ec;
  for (const auto& entry :
       std::filesystem::directory_iterator(path.parent_path(), ec)) {
    if (std::filesystem::equivalent(entry.path(), path, ec)) {
      return entry.path();
    }
  }
  return path;
}

int xe_embed_launch(const char* gamePath) {
  if (g_root.empty() || g_emulator) {
    g_error = "Xenia is not ready for a new game.";
    return 1;
  }
  std::promise<std::string> ready;
  std::future<std::string> result = ready.get_future();
  std::thread(
      [path = AsListed(std::filesystem::absolute(gamePath))](
          std::promise<std::string> ready) {
        threading::set_name("Emulator");
        const std::string error = Start(path);
        ready.set_value(error);
        if (error.empty()) {
          // Stays with the title, following its relaunches, until it quits.
          g_emulator->WaitUntilExit();
          XELOGI("OpenEmuCC: the title exited");
        }
      },
      std::move(ready))
      .detach();
  g_error = result.get();
  return g_error.empty() ? 0 : 1;
}

size_t xe_embed_read_audio(int16_t* dst, size_t frames) {
  if (g_paused.load()) {
    return 0;
  }
  std::vector<float> mix(frames * 2, 0.0f);
  size_t produced = 0;
  {
    std::lock_guard<std::mutex> lock(g_audio_mutex);
    for (Driver* driver : g_drivers) {
      produced = std::max(produced, driver->Mix(mix.data(), frames));
    }
  }
  for (size_t i = 0; i < produced * 2; ++i) {
    dst[i] = int16_t(std::lrintf(std::clamp(mix[i], -1.0f, 1.0f) * 32767.0f));
  }
  return produced;
}

void xe_embed_set_input(int player, uint16_t buttons, float leftTrigger,
                        float rightTrigger, float leftX, float leftY,
                        float rightX, float rightY) {
  if (player < 0 || player >= XE_EMBED_PLAYERS) {
    return;
  }
  auto trigger = [](float v) {
    return uint8_t(std::lrintf(std::clamp(v, 0.0f, 1.0f) * 255.0f));
  };
  auto stick = [](float v) {
    return int16_t(std::lrintf(std::clamp(v, -1.0f, 1.0f) * 32767.0f));
  };
  std::lock_guard<std::mutex> lock(g_pad_mutex);
  Pad& pad = g_pads[player];
  pad.active = true;
  pad.packet++;
  pad.state.buttons = buttons;
  pad.state.left_trigger = trigger(leftTrigger);
  pad.state.right_trigger = trigger(rightTrigger);
  pad.state.thumb_lx = stick(leftX);
  pad.state.thumb_ly = stick(leftY);
  pad.state.thumb_rx = stick(rightX);
  pad.state.thumb_ry = stick(rightY);
}

void xe_embed_set_paused(int paused) {
  {
    std::lock_guard<std::mutex> lock(g_pause_mutex);
    g_paused.store(paused != 0);
  }
  g_pause_cv.notify_all();
}

const char* xe_embed_last_error(void) { return g_error.c_str(); }

void xe_embed_shutdown(void) {
  xe_embed_set_video_callback(nullptr, nullptr);
  xe_embed_set_paused(1);  // the game stays frozen until the process is gone
  if (!g_emulator) {
    return;
  }
  FlushLog();
  // Guest and GPU threads cannot be joined, so static destructors would crash
  // under them. Registered last, this runs first at exit and skips the rest.
  static const bool registered = std::atexit([] { _exit(0); }) == 0;
  (void)registered;
}
