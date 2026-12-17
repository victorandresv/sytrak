// OpenEmuCC: runs Cemu without its wxWidgets GUI.
// Startup order and the MLC layout follow Cemu's gui/wxgui/CemuApp.cpp and src/main.cpp (MPL-2.0, (c) Cemu Project).
#include "Common/precompiled.h"

#include "cemu_embed.h"

#include "Cafe/CafeSystem.h"
#include "Cafe/GraphicPack/GraphicPack2.h"
#include "Cafe/HW/Espresso/PPCState.h"
#include "Cafe/HW/Latte/Renderer/Metal/MetalRenderer.h"
#include "Cafe/HW/Latte/Renderer/Renderer.h"
#include "Cemu/ncrypto/ncrypto.h"
#include "Cafe/TitleList/SaveList.h"
#include "Cafe/TitleList/TitleInfo.h"
#include "Cafe/TitleList/TitleList.h"
#include "audio/IAudioAPI.h"
#include "config/ActiveSettings.h"
#include "config/CemuConfig.h"
#include "gui/interface/WindowSystem.h"
#include "input/InputManager.h"
#include "util/crypto/aes128.h"

#include <condition_variable>
#include <execinfo.h>

// ---- globals Cemu expects from its main.cpp ----
std::atomic_bool g_isGPUInitFinished = false;
std::wstring executablePath;

namespace
{
std::mutex g_stateMutex;
std::string g_lastError;
int g_width = 1280, g_height = 720;
std::atomic<double> g_fps{0.0};
std::atomic_bool g_gameExited{false};
cemu_video_cb g_videoCb = nullptr;
void* g_videoUser = nullptr;

void SetError(std::string message)
{
	std::lock_guard lock(g_stateMutex);
	g_lastError = std::move(message);
}

// ---- audio: TV output goes to a ring buffer that the host drains at 48 kHz ----
class AudioRing
{
  public:
	size_t Count()
	{
		std::lock_guard lock(m_mutex);
		return m_count;
	}
	bool Push(const int16_t* data, size_t n)
	{
		std::lock_guard lock(m_mutex);
		if (m_data.size() - m_count < n)
			return false;
		for (size_t i = 0; i < n; i++)
			m_data[(m_read + m_count + i) % m_data.size()] = data[i];
		m_count += n;
		return true;
	}
	size_t Pop(int16_t* out, size_t n)
	{
		std::lock_guard lock(m_mutex);
		n = std::min(n, m_count);
		for (size_t i = 0; i < n; i++)
			out[i] = m_data[(m_read + i) % m_data.size()];
		m_read = (m_read + n) % m_data.size();
		m_count -= n;
		return n;
	}

  private:
	std::mutex m_mutex;
	std::vector<int16_t> m_data = std::vector<int16_t>(48000 * 2); // one second of stereo
	size_t m_read = 0, m_count = 0;
};
AudioRing g_audioRing;

class EmbedAudio final : public IAudioAPI
{
  public:
	using IAudioAPI::IAudioAPI;
	AudioAPI GetType() const override { return Cubeb; } // reuses an existing enum value, nothing branches on it for us
	bool NeedAdditionalBlocks() const override { return g_audioRing.Count() < (size_t)GetAudioDelay() * (m_bytesPerBlock / 2); }
	bool FeedBlock(sint16* data) override
	{
		const size_t n = m_bytesPerBlock / 2;
		std::vector<int16_t> scaled;
		if (m_volume > 0 && m_volume < 100)
		{
			scaled.assign(data, data + n);
			for (auto& s : scaled)
				s = (int16_t)((int32_t)s * m_volume / 100);
			data = scaled.data();
		}
		return g_audioRing.Push(data, n); // dropped when the host is not draining
	}
	bool Play() override { m_playing = true; return true; }
	bool Stop() override { m_playing = false; return true; }
};

AudioAPIPtr MakeEmbedAudio(IAudioAPI::AudioType type, sint32 rate, sint32 channels, sint32 samplesPerBlock, sint32 bitsPerSample)
{
	if (type != IAudioAPI::AudioType::TV)
		return {}; // GamePad speaker and portal are not routed yet
	auto device = std::make_unique<EmbedAudio>(rate, channels, samplesPerBlock, bitsPerSample);
	device->SetVolume(100);
	return device;
}

// ---- video ----
void OnFrame(const void* pixels, uint32 width, uint32 height, uint32 bytesPerRow, bool mainWindow, void*)
{
	if (mainWindow && g_videoCb)
		g_videoCb(pixels, (int)width, (int)height, (int)bytesPerRow, g_videoUser);
}

// ---- tells Cemu how to create its renderer and learn about game exit ----
class EmbedSystem final : public CafeSystem::SystemImplementation
{
  public:
	void CafeRecreateCanvas() override { CreateCanvas(); }
	void CafePPCProcessExit() override { g_gameExited = true; }
	static void CreateCanvas()
	{
		g_renderer = std::make_unique<MetalRenderer>();
		MetalRenderer::GetInstance()->InitializeLayer({g_width, g_height}, true);
	}
};
EmbedSystem g_embedSystem;

bool CreateDefaultMLCFiles(const fs::path& mlc)
{
	std::error_code ec;
	const fs::path directories[] = {
		mlc,
		mlc / "sys",
		mlc / "usr",
		mlc / "usr/title/00050000", // base
		mlc / "usr/title/0005000c", // dlc
		mlc / "usr/title/0005000e", // update
		mlc / "usr/save/00050010/1004a000/user/common/db", // Mii Maker save folders
		mlc / "usr/save/00050010/1004a100/user/common/db",
		mlc / "usr/save/00050010/1004a200/user/common/db",
		mlc / "sys/title/0005001b/1005c000/content" // lang files
	};
	for (auto& path : directories)
	{
		fs::create_directories(path, ec);
		if (!fs::is_directory(path, ec))
			return false;
	}
	const fs::path langDir = mlc / "sys/title/0005001b/1005c000/content";
	if (!fs::exists(langDir / "language.txt", ec))
	{
		std::ofstream file(langDir / "language.txt");
		const char* langStrings[] = {"ja", "en", "fr", "de", "it", "es", "zh", "ko", "nl", "pt", "ru", "zh"};
		for (const char* lang : langStrings)
			file << fmt::format(R"("{}",)", lang) << std::endl;
	}
	if (!fs::exists(langDir / "country.txt", ec))
	{
		std::ofstream file(langDir / "country.txt");
		for (sint32 i = 0; i < NCrypto::GetCountryCount(); i++)
		{
			const char* countryCode = NCrypto::GetCountryAsString(i);
			if (boost::iequals(countryCode, "NN"))
				file << "NULL," << std::endl;
			else
				file << fmt::format(R"("{}",)", countryCode) << std::endl;
		}
	}
	return fs::exists(langDir / "language.txt", ec) && fs::exists(langDir / "country.txt", ec);
}
} // namespace

// ---- WindowSystem: the GUI-side interface Cemu calls into; here a window that does not exist ----
namespace WindowSystem
{
static WindowInfo s_windowInfo;

void ShowErrorDialog(std::string_view message, std::string_view title, std::optional<ErrorCategory>)
{
	SetError(title.empty() ? std::string(message) : fmt::format("{}: {}", title, message));
}
void Create() {}
WindowInfo& GetWindowInfo() { return s_windowInfo; }
void UpdateWindowTitles(bool, bool, double fps) { g_fps = fps; }
void GetWindowSize(int& w, int& h) { w = s_windowInfo.width; h = s_windowInfo.height; }
void GetPadWindowSize(int& w, int& h) { w = s_windowInfo.pad_width; h = s_windowInfo.pad_height; }
void GetWindowPhysSize(int& w, int& h) { w = s_windowInfo.phys_width; h = s_windowInfo.phys_height; }
void GetPadWindowPhysSize(int& w, int& h) { w = s_windowInfo.phys_pad_width; h = s_windowInfo.phys_pad_height; }
double GetWindowDPIScale() { return 1.0; }
double GetPadDPIScale() { return 1.0; }
bool IsPadWindowOpen() { return false; }
bool IsKeyDown(uint32) { return false; }
bool IsKeyDown(PlatformKeyCodes) { return false; }
std::string GetKeyCodeName(uint32) { return {}; }
bool InputConfigWindowHasFocus() { return false; }
void NotifyGameLoaded() {}
void NotifyGameExited() {}
void RefreshGameList() {}
bool IsFullScreen() { return false; }
void CaptureInput(const ControllerState&, const ControllerState&) {}
} // namespace WindowSystem

// ---- C API ----
extern "C" int cemu_embed_init(const char* dataDir, const char* userDir, int width, int height)
{
	if (getenv("CEMU_EMBED_TRACE_TERMINATE"))
		std::set_terminate([] { void* bt[64]; backtrace_symbols_fd(bt, backtrace(bt, 64), 2); abort(); });
	try
	{
		g_width = width;
		g_height = height;
		auto& info = WindowSystem::GetWindowInfo();
		info.app_active = true;
		info.width = info.phys_width = width;
		info.height = info.phys_height = height;
		info.dpi_scale = info.pad_dpi_scale = 1.0;
		info.pad_open = false;
		info.window_main.backend = info.canvas_main.backend = WindowSystem::WindowHandleInfo::Backend::Cocoa;

		const fs::path user = fs::path(userDir), data = fs::path(dataDir);
		std::error_code ec;
		fs::create_directories(user, ec);
		fs::create_directories(user / "controllerProfiles", ec);
		fs::create_directories(user / "memorySearcher", ec);

		executablePath = (data / "Cemu").wstring();
		std::set<fs::path> failedWriteAccess;
		ActiveSettings::SetPaths(true, data / "Cemu", user, user, user, data, failedWriteAccess);
		if (!failedWriteAccess.empty())
		{
			SetError("cannot write to " + _pathToUtf8(*failedWriteAccess.begin()));
			return 1;
		}

		GetConfigHandle().SetFilename((user / "settings.xml").generic_wstring());
		const bool firstStart = !fs::exists(user / "settings.xml", ec);
		if (firstStart)
			GetConfigHandle().Save();
		if (!CreateDefaultMLCFiles(ActiveSettings::GetMlcPath()))
		{
			SetError("cannot create the MLC folder at " + _pathToUtf8(ActiveSettings::GetMlcPath()));
			return 1;
		}
		ActiveSettings::Init();

		AES128_init();
		PPCTimer_init();
		GetConfigHandle().Load();
		GetConfig().graphic_api = GraphicAPI::kMetal;
		GetConfig().tv_channels = kStereo;
		GetConfig().vsync = 0;
		GetConfig().notification.position = ScreenPosition::kDisabled;
		GetConfig().overlay.position = ScreenPosition::kDisabled;

		g_embedAudioFactory = &MakeEmbedAudio;
		g_metalFrameSink = &OnFrame;

		GraphicPack2::LoadAll();
		InputManager::instance().load();
		CafeSystem::Initialize();
		CafeSystem::SetImplementation(&g_embedSystem);

		CafeTitleList::Initialize(ActiveSettings::GetUserDataPath("title_list_cache.xml"));
		const fs::path mlcPath = ActiveSettings::GetMlcPath();
		CafeTitleList::SetMLCPath(mlcPath);
		CafeTitleList::Refresh();
		CafeSaveList::Initialize();
		CafeSaveList::SetMLCPath(mlcPath);
		CafeSaveList::Refresh();
		return 0;
	}
	catch (const std::exception& ex)
	{
		SetError(ex.what());
		return 1;
	}
}

extern "C" void cemu_embed_set_video_callback(cemu_video_cb cb, void* user)
{
	g_videoUser = user;
	g_videoCb = cb;
}

extern "C" int cemu_embed_launch(const char* gamePath)
{
	try
	{
		SetError({});
		const fs::path path = _utf8ToPath(gamePath);
		TitleInfo launchTitle{path};
		if (!launchTitle.IsValid())
		{
			std::string reason = "unable to read the title: " + std::string(gamePath);
			if (launchTitle.GetInvalidReason() == TitleInfo::InvalidReason::NO_DISC_KEY)
				reason += " (no matching disc key in keys.txt)";
			else if (launchTitle.GetInvalidReason() == TitleInfo::InvalidReason::NO_TITLE_TIK)
				reason += " (title.tik is missing)";
			SetError(reason);
			return 1;
		}
		CafeTitleList::AddTitleFromPath(path);
		TitleId baseTitleId;
		if (!CafeTitleList::FindBaseTitleId(launchTitle.GetAppTitleId(), baseTitleId))
		{
			SetError("the base files of this title were not found");
			return 1;
		}
		const auto status = CafeSystem::PrepareForegroundTitle(baseTitleId);
		if (status != CafeSystem::PREPARE_STATUS_CODE::SUCCESS)
		{
			SetError(fmt::format("PrepareForegroundTitle failed ({})", (int)status));
			return 1;
		}
		g_gameExited = false;
		EmbedSystem::CreateCanvas();
		CafeSystem::LaunchForegroundTitle();
		return 0;
	}
	catch (const std::exception& ex)
	{
		SetError(ex.what());
		return 1;
	}
}

extern "C" size_t cemu_embed_read_audio(int16_t* dst, size_t frames)
{
	return g_audioRing.Pop(dst, frames * 2) / 2;
}

extern "C" const char* cemu_embed_last_error(void)
{
	static thread_local std::string copy;
	std::lock_guard lock(g_stateMutex);
	copy = g_lastError;
	return copy.c_str();
}

extern "C" void cemu_embed_shutdown(void)
{
	CafeSystem::Shutdown(); // also stops a running title and the IOSU module threads
	if (auto* mtlr = (MetalRenderer*)g_renderer.get())
		mtlr->ShutdownLayer(true);
	g_videoCb = nullptr;
	InputManager::instance().Shutdown(); // joins the input thread, otherwise exit() terminates in ~InputManager
}
