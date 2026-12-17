#include "oe_dolphin.h"

#include <algorithm>
#include <atomic>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "AudioCommon/Mixer.h"
#include "AudioCommon/SoundStream.h"
#include "Common/Config/Config.h"
#include "Common/FileUtil.h"
#include "Common/WindowSystemInfo.h"
#include "Core/Boot/Boot.h"
#include "Core/BootManager.h"
#include "Core/Config/GraphicsSettings.h"
#include "Core/Config/MainSettings.h"
#include "Core/Config/WiimoteSettings.h"
#include "Core/Core.h"
#include "Core/HW/ProcessorInterface.h"
#include "Core/HW/Wiimote.h"
#include "Core/Host.h"
#include "Core/State.h"
#include "Core/System.h"
#include "DiscIO/Volume.h"
#include "InputCommon/ControllerInterface/ControllerInterface.h"
#include "InputCommon/ControllerInterface/CoreDevice.h"
#include "UICommon/UICommon.h"
#include "VideoCommon/FrameDumper.h"
#include "VideoCommon/VideoConfig.h"

// --- Host callbacks: there is no Dolphin UI, so they do nothing. -----------------------------

std::vector<std::string> Host_GetPreferredLocales() { return {}; }
void Host_PPCSymbolsChanged() {}
void Host_PPCBreakpointsChanged() {}
bool Host_UIBlocksControllerState() { return false; }
void Host_Message(const HostMessageID) {}
void Host_UpdateTitle(const std::string&) {}
void Host_UpdateDisasmDialog() {}
void Host_JitCacheInvalidation() {}
void Host_JitProfileDataWiped() {}
void Host_RequestRenderWindowSize(int, int) {}
bool Host_RendererHasFocus() { return true; }
bool Host_RendererHasFullFocus() { return true; }
bool Host_RendererIsFullscreen() { return false; }
bool Host_TASInputHasFocus() { return false; }
void Host_YieldToUI() {}
void Host_TitleChanged() {}
void Host_UpdateDiscordClientID(const std::string&) {}
bool Host_UpdateDiscordPresenceRaw(const std::string&, const std::string&, const std::string&,
                                   const std::string&, const std::string&, const std::string&,
                                   const int64_t, const int64_t, const int, const int)
{
  return false;
}
std::unique_ptr<GBAHostInterface> Host_CreateGBAHost(std::weak_ptr<HW::GBA::Core>) { return nullptr; }

namespace
{
constexpr int kPorts = 4;
std::atomic<float> g_values[kPorts][OE_CONTROL_COUNT];
WindowSystemInfo g_wsi;
bool g_initialized = false;
bool g_controllers_ready = false;

// --- Video: the newest frame handed over by Dolphin's frame dumper. ---------------------------

std::mutex g_frame_mutex;
std::vector<uint8_t> g_frame;
int g_frame_width = 0, g_frame_height = 0;
uint64_t g_frame_serial = 0, g_frame_taken = 0;

void FrameSink(const u8* rgba, int width, int height, int stride, void*)
{
  std::lock_guard lock(g_frame_mutex);
  g_frame.resize(static_cast<size_t>(width) * height * 4);
  for (int y = 0; y < height; y++)
    std::memcpy(&g_frame[static_cast<size_t>(y) * width * 4], rgba + static_cast<size_t>(y) * stride,
                static_cast<size_t>(width) * 4);
  g_frame_width = width;
  g_frame_height = height;
  g_frame_serial++;
}

// --- Input: one Dolphin device per port, fed from g_values. -----------------------------------

class OEInput : public ciface::Core::Device::Input
{
public:
  // sign 0: the value as is (buttons, triggers); +1/-1: the positive/negative half of an axis.
  OEInput(std::string name, std::atomic<float>* value, int sign)
      : m_name(std::move(name)), m_value(value), m_sign(sign)
  {
  }
  std::string GetName() const override { return m_name; }
  ControlState GetState() const override
  {
    const float v = m_value->load(std::memory_order_relaxed);
    return m_sign == 0 ? v : std::max(0.f, v * m_sign);
  }

private:
  std::string m_name;
  std::atomic<float>* m_value;
  int m_sign;
};

class OEDevice : public ciface::Core::Device
{
public:
  explicit OEDevice(int port)
  {
    static const char* buttons[] = {"A", "B", "X", "Y", "Z", "Start", "Up", "Down", "Left", "Right"};
    for (int i = OE_GC_A; i <= OE_GC_RIGHT; i++)
      AddInput(new OEInput(std::string("Button ") + buttons[i], &g_values[port][i], 0));
    static const struct { const char* name; int control; } axes[] = {
        {"Main X", OE_GC_MAIN_X}, {"Main Y", OE_GC_MAIN_Y}, {"C X", OE_GC_C_X}, {"C Y", OE_GC_C_Y}};
    for (const auto& axis : axes)
    {
      AddInput(new OEInput(std::string(axis.name) + "+", &g_values[port][axis.control], +1));
      AddInput(new OEInput(std::string(axis.name) + "-", &g_values[port][axis.control], -1));
    }
    AddInput(new OEInput("Trigger L", &g_values[port][OE_GC_TRIGGER_L], 0));
    AddInput(new OEInput("Trigger R", &g_values[port][OE_GC_TRIGGER_R], 0));

    static const char* wii_buttons[] = {"A", "B", "1", "2", "-", "+", "Home", "Up", "Down", "Left", "Right", "C", "Z", "Shake"};
    for (int i = OE_WII_A; i <= OE_WII_SHAKE; i++)
      AddInput(new OEInput(std::string("Wii ") + wii_buttons[i - OE_WII_A], &g_values[port][i], 0));
    static const struct { const char* name; int control; } wii_axes[] = {
        {"Nunchuk X", OE_WII_NUN_X}, {"Nunchuk Y", OE_WII_NUN_Y}, {"Pointer X", OE_WII_PTR_X}, {"Pointer Y", OE_WII_PTR_Y}};
    for (const auto& axis : wii_axes)
    {
      AddInput(new OEInput(std::string(axis.name) + "+", &g_values[port][axis.control], +1));
      AddInput(new OEInput(std::string(axis.name) + "-", &g_values[port][axis.control], -1));
    }
  }
  std::string GetName() const override { return "Pad"; }
  std::string GetSource() const override { return "OpenEmu"; }
};

// Maps every GameCube pad to its OpenEmu device ("OpenEmu/<port>/Pad").
void WriteGCPadConfig()
{
  std::string ini;
  for (int port = 0; port < kPorts; port++)
  {
    ini += "[GCPad" + std::to_string(port + 1) + "]\n";
    ini += "Device = OpenEmu/" + std::to_string(port) + "/Pad\n";
    static const struct { const char* key; const char* control; } map[] = {
        {"Buttons/A", "Button A"}, {"Buttons/B", "Button B"}, {"Buttons/X", "Button X"},
        {"Buttons/Y", "Button Y"}, {"Buttons/Z", "Button Z"}, {"Buttons/Start", "Button Start"},
        {"D-Pad/Up", "Button Up"}, {"D-Pad/Down", "Button Down"}, {"D-Pad/Left", "Button Left"},
        {"D-Pad/Right", "Button Right"},
        {"Main Stick/Up", "Main Y+"}, {"Main Stick/Down", "Main Y-"},
        {"Main Stick/Left", "Main X-"}, {"Main Stick/Right", "Main X+"},
        {"C-Stick/Up", "C Y+"}, {"C-Stick/Down", "C Y-"},
        {"C-Stick/Left", "C X-"}, {"C-Stick/Right", "C X+"},
        {"Triggers/L", "Trigger L"}, {"Triggers/R", "Trigger R"},
        {"Triggers/L-Analog", "Trigger L"}, {"Triggers/R-Analog", "Trigger R"}};
    for (const auto& m : map)
      ini += std::string(m.key) + " = `" + m.control + "`\n";
  }
  File::CreateFullPath(File::GetUserPath(D_CONFIG_IDX));
  std::ofstream(File::GetUserPath(D_CONFIG_IDX) + "GCPadNew.ini") << ini;
}

// Maps every emulated Wii Remote (with Nunchuk) to its OpenEmu device. Held sideways for the games
// that are played that way (the d-pad and tilt are then rotated by Dolphin).
void WriteWiimoteConfig(bool sideways)
{
  std::string ini;
  for (int port = 0; port < kPorts; port++)
  {
    ini += "[Wiimote" + std::to_string(port + 1) + "]\n";
    ini += "Device = OpenEmu/" + std::to_string(port) + "/Pad\n";
    ini += "Extension = Nunchuk\n";
    ini += std::string("Options/Sideways Wiimote = ") + (sideways ? "True" : "False") + "\n";
    static const struct { const char* key; const char* control; } map[] = {
        {"Buttons/A", "Wii A"}, {"Buttons/B", "Wii B"}, {"Buttons/1", "Wii 1"}, {"Buttons/2", "Wii 2"},
        {"Buttons/-", "Wii -"}, {"Buttons/+", "Wii +"}, {"Buttons/Home", "Wii Home"},
        {"D-Pad/Up", "Wii Up"}, {"D-Pad/Down", "Wii Down"}, {"D-Pad/Left", "Wii Left"}, {"D-Pad/Right", "Wii Right"},
        {"IR/Up", "Pointer Y+"}, {"IR/Down", "Pointer Y-"}, {"IR/Left", "Pointer X-"}, {"IR/Right", "Pointer X+"},
        {"Shake/X", "Wii Shake"}, {"Shake/Y", "Wii Shake"}, {"Shake/Z", "Wii Shake"},
        {"Nunchuk/Buttons/C", "Wii C"}, {"Nunchuk/Buttons/Z", "Wii Z"},
        {"Nunchuk/Stick/Up", "Nunchuk Y+"}, {"Nunchuk/Stick/Down", "Nunchuk Y-"},
        {"Nunchuk/Stick/Left", "Nunchuk X-"}, {"Nunchuk/Stick/Right", "Nunchuk X+"}};
    for (const auto& m : map)
      ini += std::string(m.key) + " = `" + m.control + "`\n";
  }
  File::CreateFullPath(File::GetUserPath(D_CONFIG_IDX));
  std::ofstream(File::GetUserPath(D_CONFIG_IDX) + "WiimoteNew.ini") << ini;
}
}  // namespace

// --- API ----------------------------------------------------------------------------------------

bool oe_dolphin_init(const char* sys_dir, const char* user_dir)
{
  if (g_initialized)
    return true;

  setenv("DOLPHIN_SYS_DIRECTORY", sys_dir, 1);  // before anything touches File::
  UICommon::SetUserDirectory(user_dir);
  UICommon::Init();

  g_wsi.type = WindowSystemType::Headless;

  Config::SetBase(Config::MAIN_GFX_BACKEND, std::string("Metal"));
  Config::SetBase(Config::MAIN_AUDIO_BACKEND, std::string(BACKEND_NULLSOUND));  // we pull the mixer
  Config::SetBase(Config::MAIN_SKIP_IPL, true);
  Config::SetBase(Config::GFX_EFB_SCALE, 2);
  Config::SetBase(Config::GFX_FRAME_DUMPS_RESOLUTION_TYPE,
                  FrameDumpResolutionType::XFBAspectRatioCorrectedResolution);
  Config::SetBase(Config::GFX_VSYNC, false);

  FrameDumper::SetFrameSink(FrameSink, nullptr);

  g_initialized = true;
  return true;
}

bool oe_dolphin_boot(const char* game_path)
{
  if (!g_initialized)
    return false;
  auto boot = BootParameters::GenerateFromFile(game_path);
  if (!boot)
    return false;

  // Wii titles played with the Wii Remote on its side (New Super Mario Bros. Wii, Donkey Kong Country Returns).
  bool sideways = false;
  if (auto disc = DiscIO::CreateDisc(game_path))
  {
    const std::string id = disc->GetGameID();
    sideways = id.rfind("SMN", 0) == 0 || id.rfind("SF8", 0) == 0;
  }

  // Controllers are set up here because their configuration depends on the game.
  if (!g_controllers_ready)
  {
    for (int i = 0; i < kPorts; i++)
      Config::SetBase(Config::GetInfoForWiimoteSource(i), WiimoteSource::Emulated);
    WriteGCPadConfig();
    WriteWiimoteConfig(sideways);
    UICommon::InitControllers(g_wsi);
    for (int port = 0; port < kPorts; port++)
      g_controller_interface.AddDevice(std::make_shared<OEDevice>(port));
    g_controllers_ready = true;
  }
  return BootManager::BootCore(Core::System::GetInstance(), std::move(boot), g_wsi);
}

bool oe_dolphin_is_running() { return Core::IsRunning(Core::System::GetInstance()); }

void oe_dolphin_shutdown()
{
  if (!g_initialized)
    return;
  auto& system = Core::System::GetInstance();
  Core::Stop(system);
  Core::Shutdown(system);
  UICommon::ShutdownControllers();
  UICommon::Shutdown();
  g_initialized = false;
}

void oe_dolphin_set_paused(bool paused)
{
  Core::SetState(Core::System::GetInstance(), paused ? Core::State::Paused : Core::State::Running);
}

void oe_dolphin_set_scale(int scale) { Config::SetBase(Config::GFX_EFB_SCALE, std::clamp(scale, 1, 6)); }

void oe_dolphin_reset() { Core::System::GetInstance().GetProcessorInterface().ResetButton_Tap(); }

bool oe_dolphin_copy_frame(uint8_t* dst, int dst_stride, int dst_height)
{
  std::lock_guard lock(g_frame_mutex);
  if (g_frame_serial == g_frame_taken || g_frame_width == 0)
    return false;
  const int rows = std::min(g_frame_height, dst_height);
  const size_t row_bytes = std::min<size_t>(static_cast<size_t>(g_frame_width) * 4, dst_stride);
  for (int y = 0; y < rows; y++)
    std::memcpy(dst + static_cast<size_t>(y) * dst_stride, &g_frame[static_cast<size_t>(y) * g_frame_width * 4],
                row_bytes);
  g_frame_taken = g_frame_serial;
  return true;
}

void oe_dolphin_frame_size(int* width, int* height)
{
  std::lock_guard lock(g_frame_mutex);
  *width = g_frame_width;
  *height = g_frame_height;
}

// NullSound marks the mixer as "no output" (rate 0), which makes it drop every sample.
// We pull the mixer ourselves, so give it a real output rate.
static Mixer* GetPullMixer()
{
  SoundStream* stream = Core::System::GetInstance().GetSoundStream();
  Mixer* mixer = stream ? stream->GetMixer() : nullptr;
  if (mixer && !mixer->IsOutputSampleRateValid())
    mixer->SetSampleRate(48000);
  return mixer;
}

int oe_dolphin_audio_rate()
{
  Mixer* mixer = GetPullMixer();
  return mixer ? static_cast<int>(mixer->GetSampleRate()) : 48000;
}

int oe_dolphin_pull_audio(int16_t* stereo, int max_frames)
{
  Mixer* mixer = GetPullMixer();
  return mixer ? static_cast<int>(mixer->Mix(stereo, max_frames)) : 0;
}

void oe_dolphin_set_input(int port, int control, float value)
{
  if (port >= 0 && port < kPorts && control >= 0 && control < OE_CONTROL_COUNT)
    g_values[port][control].store(value, std::memory_order_relaxed);
}

bool oe_dolphin_save_state(const char* path)
{
  State::SaveAs(Core::System::GetInstance(), path);
  return true;
}

bool oe_dolphin_load_state(const char* path)
{
  State::LoadAs(Core::System::GetInstance(), path);
  return true;
}
