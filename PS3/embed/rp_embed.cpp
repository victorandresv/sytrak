// What rpcs3qt does for the emulator, without Qt: callbacks, a "main" thread,
// an off-screen Metal layer whose frames are handed to the host, and audio that
// the host pulls.
#include "rp_embed.h"
#include "rp_internal.h"

#include "Emu/System.h"
#include "Emu/emu_callbacks.h"
#include "Emu/system_config.h"
#include "Emu/IdManager.h"
#include "Emu/RSX/GSFrameBase.h"
#include "Emu/RSX/Core/RSXRendererFactory.h"
#include "Emu/RSX/Overlays/overlays.h"
#include "Emu/Io/Null/NullKeyboardHandler.h"
#include "Emu/Io/Null/NullMouseHandler.h"
#include "Emu/Io/Null/null_camera_handler.h"
#include "Emu/Io/Null/null_music_handler.h"
#include "Emu/Audio/AudioBackend.h"
#include "Emu/Audio/Null/null_enumerator.h"
#include "Input/pad_thread.h"
#include "Utilities/File.h"
#include "Utilities/Thread.h"
#include "util/logs.hpp"
#include "util/video_provider.h"
#include "util/video_source.h"
#include "Emu/localized_string_id.h"
#include "Emu/system_progress.hpp"

#include <filesystem>

#include <condition_variable>
#include <deque>
#include <thread>
#include <cstdio>
#include <sys/resource.h>

LOG_CHANNEL(embed_log, "OpenEmu");

extern atomic_t<recording_mode> g_recording_mode;
extern atomic_t<bool> g_game_window_focused;

[[noreturn]] void report_fatal_error(std::string_view text, bool /*is_html*/ = false, bool /*include_help_text*/ = true)
{
	std::fprintf(stderr, "RPCS3 fatal error: %.*s\n", static_cast<int>(text.size()), text.data());
	std::abort();
}

void qt_events_aware_op(int repeat_duration_ms, std::function<bool()> wrapped_op)
{
	while (!wrapped_op())
	{
		std::this_thread::sleep_for(std::chrono::milliseconds(std::max(repeat_duration_ms, 1)));
	}
}

namespace
{
	rp_video_callback s_video = nullptr;
	void* s_video_user = nullptr;
	atomic_t<bool> s_missing_firmware = false;

	// The thread the emulator treats as the application's main one
	struct main_thread
	{
		std::mutex mutex;
		std::condition_variable cv;
		std::deque<std::pair<std::function<void()>, atomic_t<u32>*>> queue;
		std::thread::id id;

		main_thread()
		{
			std::thread thread([this]
			{
				while (true)
				{
					std::unique_lock lock(mutex);
					cv.wait(lock, [this] { return !queue.empty(); });
					auto [func, wake_up] = std::move(queue.front());
					queue.pop_front();
					lock.unlock();

					call(func, wake_up);
				}
			});
			id = thread.get_id();
			thread.detach();
		}

		static void call(const std::function<void()>& func, atomic_t<u32>* wake_up)
		{
			func();

			if (wake_up)
			{
				*wake_up = 1;
				wake_up->notify_one();
			}
		}

		void post(std::function<void()> func, atomic_t<u32>* wake_up = nullptr)
		{
			// The emulator also asks from this thread and waits for the answer
			if (std::this_thread::get_id() == id)
			{
				call(func, wake_up);
				return;
			}

			{
				std::lock_guard lock(mutex);
				queue.emplace_back(std::move(func), wake_up);
			}
			cv.notify_one();
		}

		// From any thread but this one
		void run(std::function<void()> func)
		{
			atomic_t<u32> done = 0;
			post(std::move(func), &done);
			while (!done)
			{
				done.wait(0);
			}
		}
	};

	main_thread& emu_main()
	{
		static main_thread* thread = new main_thread;
		return *thread;
	}

	class embed_frame final : public GSFrameBase
	{
		void* m_host = rp_create_layer_host(1280, 720);

	public:
		~embed_frame() override { rp_destroy_layer_host(m_host); }
		void close() override {}
		void reset() override {}
		video_renderer renderer() const override { return g_cfg.video.renderer; }
		bool shown() override { return true; }
		void hide() override {}
		void show() override {}
		void toggle_fullscreen() override {}
		void delete_context(draw_context_t) override {}
		draw_context_t make_context() override { return nullptr; }
		void set_current(draw_context_t) override {}
		void flip(draw_context_t, bool) override {}
		int client_width() override { return 1280; }
		int client_height() override { return 720; }
		f64 client_display_rate() override { return 60.; }
		bool has_alpha() override { return false; }
		display_handle_t handle() const override { return m_host; }
		bool can_consume_frame() const override { return s_video != nullptr; }

		void present_frame(std::vector<u8>&& data, u32 pitch, u32 width, u32 height, bool is_bgra) const override
		{
			s_video(data.data(), width, height, pitch, is_bgra, s_video_user);
		}

		void take_screenshot(std::vector<u8>&&, u32, u32, bool) override {}
		void update_title(double) override {}
	};

	class embed_audio final : public AudioBackend
	{
		bool m_playing = false;

	public:
		std::string_view GetName() const override { return "OpenEmu"sv; }

		bool Open(std::string_view, AudioFreq freq, AudioSampleSize sample_size, AudioChannelCnt ch_cnt, audio_channel_layout layout) override
		{
			std::lock_guard lock(m_cb_mutex);
			m_sampling_rate = freq;
			m_sample_size = sample_size;
			setup_channel_layout(static_cast<u32>(ch_cnt), 2, layout, embed_log);
			return true;
		}

		void Close() override { m_playing = false; }
		f64 GetCallbackFrameLen() override { return 0.01; }
		void Play() override { m_playing = true; }
		void Pause() override { m_playing = false; }
		bool IsPlaying() override { return m_playing; }

		int read(s16* out, int frames)
		{
			std::unique_lock lock(m_cb_mutex, std::try_to_lock);
			if (!lock || !m_playing || !m_write_callback || m_sampling_rate != AudioFreq::FREQ_48K)
			{
				return 0;
			}

			const u32 channels = m_channels;
			const u32 frame_bytes = channels * static_cast<u32>(m_sample_size);
			static std::vector<u8> buffer;
			buffer.resize(frames * frame_bytes);
			const int got = static_cast<int>(m_write_callback(frames * frame_bytes, buffer.data()) / frame_bytes);

			for (int i = 0; i < got; i++)
			{
				for (u32 c = 0; c < 2; c++)
				{
					const usz at = i * channels + std::min(c, channels - 1);
					out[i * 2 + c] = m_sample_size == AudioSampleSize::S16
						? reinterpret_cast<const s16*>(buffer.data())[at]
						: static_cast<s16>(std::clamp(reinterpret_cast<const f32*>(buffer.data())[at], -1.f, 1.f) * 32767.f);
				}
			}

			return got;
		}
	};

	std::mutex s_audio_mutex;
	std::weak_ptr<embed_audio> s_audio;

	// The disc's preview music and video in RPCS3's own menus need Qt: silent and blank here. RPCS3 insists on having one.
	class embed_video_source final : public video_source
	{
		bool m_active = false;

	public:
		void set_iso_path(const std::string&) override {}
		void set_video_path(const std::string&, bool) override {}
		void set_audio_path(const std::string&, bool) override {}
		void set_active(bool active) override { m_active = active; }
		bool get_active() const override { return m_active; }
		bool has_new() const override { return false; }
		void get_image(std::vector<u8>&, int& w, int& h, int& ch, int& bpp) override { w = h = ch = bpp = 0; }
	};

	const char* english(localized_string_id id)
	{
		switch (id)
		{
#include "rp_strings.inc"
		default: return "";
		}
	}

	std::string localized(localized_string_id id, const char* args)
	{
		std::string text = english(id);

		if (const usz at = text.find("%0"); at != std::string::npos)
		{
			text.replace(at, 2, args ? args : "");
		}

		return text;
	}

	std::u32string to_u32(const std::string& text)
	{
		std::u32string out;

		for (usz i = 0; i < text.size();)
		{
			const u8 lead = text[i++];
			const int more = lead < 0x80 ? 0 : lead < 0xE0 ? 1 : lead < 0xF0 ? 2 : 3;
			char32_t c = more ? lead & (0x3F >> more) : lead;

			for (int k = 0; k < more && i < text.size(); k++)
			{
				c = (c << 6) | (static_cast<u8>(text[i++]) & 0x3F);
			}

			out.push_back(c);
		}

		return out;
	}

	void set_callbacks()
	{
		emu_callbacks cb{};

		cb.call_from_main_thread = [](std::function<void()> func, atomic_t<u32>* wake_up) { emu_main().post(std::move(func), wake_up); };
		cb.on_run = [](bool) {};
		cb.on_pause = [] {};
		cb.on_resume = [] {};
		cb.on_stop = [] {};
		cb.on_ready = [] {};
		cb.on_missing_fw = [] { s_missing_firmware = true; };
		cb.on_emulation_stop_no_response = [](std::shared_ptr<atomic_t<bool>>, int) {};
		cb.on_save_state_progress = [](std::shared_ptr<atomic_t<bool>>, stx::shared_ptr<utils::serial>, stx::atomic_ptr<std::string>*, std::shared_ptr<void>) {};
		cb.enable_disc_eject = [](bool) {};
		cb.enable_disc_insert = [](bool) {};
		cb.try_to_quit = [](bool, std::function<void()> on_exit) { if (on_exit) on_exit(); return true; };
		cb.handle_taskbar_progress = [](s32, s32) {};
		cb.init_kb_handler = [] { ensure(g_fxo->init<KeyboardHandlerBase, NullKeyboardHandler>(Emu.DeserialManager())); };
		cb.init_mouse_handler = [] { ensure(g_fxo->init<MouseHandlerBase, NullMouseHandler>(Emu.DeserialManager())); };
		cb.init_pad_handler = [](std::string_view title_id)
		{
			ensure(g_fxo->init<named_thread<pad_thread>>(nullptr, nullptr, title_id));
			qt_events_aware_op(1, [] { return !!pad::g_started; });
		};
		cb.update_emu_settings = [] {};
		cb.save_emu_settings = [] {};
		cb.close_gs_frame = [] {};
		cb.get_gs_frame = []() -> std::unique_ptr<GSFrameBase> { return std::make_unique<embed_frame>(); };
		cb.replace_gs_frame = cb.get_gs_frame;
		cb.init_gs_render = [](utils::serial* ar) { rsx::create_render_thread(ar); };
		cb.get_camera_handler = []() -> std::shared_ptr<camera_handler_base> { return std::make_shared<null_camera_handler>(); };
		cb.get_music_handler = []() -> std::shared_ptr<music_handler_base> { return std::make_shared<null_music_handler>(); };
		cb.get_audio = []() -> std::shared_ptr<AudioBackend>
		{
			auto audio = std::make_shared<embed_audio>();
			std::lock_guard lock(s_audio_mutex);
			s_audio = audio;
			return audio;
		};
		cb.get_audio_enumerator = [](u64) -> std::shared_ptr<audio_device_enumerator> { return std::make_shared<null_enumerator>(); };
		cb.get_osk_dialog = []() -> std::shared_ptr<OskDialogBase> { return nullptr; };
		cb.get_localized_string = [](localized_string_id id, const char* args) { return localized(id, args); };
		cb.get_localized_u32string = [](localized_string_id id, const char* args) { return to_u32(localized(id, args)); };
		cb.get_localized_setting = [](const cfg::_base*, u32) -> std::string { return {}; };
		cb.get_photo_path = [](std::string_view) -> std::string { return {}; };
		cb.play_sound = [](const std::string&, std::optional<f32>) {};
		cb.get_image_info = [](const std::string&, std::string&, s32&, s32&, s32&) { return false; };
		cb.get_scaled_image = [](const std::string&, s32, s32, s32&, s32&, u8*, bool) { return false; };
		cb.get_font_dirs = []() -> std::vector<std::string> { return {"/System/Library/Fonts/"}; };
		cb.on_install_pkgs = [](const std::vector<std::string>&, bool) { return false; };
		cb.add_breakpoint = [](u32) {};
		cb.display_sleep_control_supported = [] { return false; };
		cb.enable_display_sleep = [](bool) {};
		cb.check_microphone_permissions = [] {};
		cb.make_video_source = []() -> std::unique_ptr<video_source> { return std::make_unique<embed_video_source>(); };

		// As the Qt frontend does: the real path, or nothing if it does not exist
		cb.resolve_path = [](std::string_view path) -> std::string
		{
			std::error_code ec;
			const auto real = std::filesystem::canonical(path, ec);
			return ec ? std::string{} : real.string();
		};
		cb.resolve_path_may_not_exist = [](std::string_view path) -> std::string
		{
			std::error_code ec;
			const auto real = std::filesystem::weakly_canonical(path, ec);
			return ec ? std::string{path} : real.string();
		};
		cb.enable_gamemode = [](bool) {};
		cb.get_database_config = [](const std::string&) -> std::string { return {}; };

		g_emu_callbacks = std::move(cb);
	}

	void init_emulator()
	{
		static bool done = false;
		if (std::exchange(done, true))
		{
			return;
		}

		// Games keep many files open
		rlimit limit{};
		if (::getrlimit(RLIMIT_NOFILE, &limit) == 0)
		{
			limit.rlim_cur = std::min<rlim_t>(limit.rlim_max, 4096);
			::setrlimit(RLIMIT_NOFILE, &limit);
		}

		static std::unique_ptr<logs::listener> log_file = logs::make_file_listener(fs::get_cache_dir() + "RPCS3.log", 512 * 1024 * 1024);
		logs::set_init({});

		set_callbacks();
		Emu.SetUsr("00000001");
		// Only rpcs3qt knows the renderers; without this the emulator draws nothing
		Emu.SetSupportedRenderers({video_renderer::null, video_renderer::vulkan});
		Emu.SetDefaultGraphicsAdapter(rp_gpu_name());
		Emu.SetDefaultRenderer(video_renderer::vulkan);
		Emu.Init();
	}
}

int rp_start(const char* game_path, rp_video_callback video, void* user, char* error, int error_size)
{
	s_video = video;
	s_video_user = user;
	s_missing_firmware = false;

	game_boot_result result{};
	const std::string path = game_path;

	emu_main().run([&]
	{
		init_emulator();

		// The renderer only reads frames back while a recording is running
		g_recording_mode = recording_mode::rpcs3;

		// Pad input is dropped while RPCS3's own window is unfocused; the host has the window
		g_game_window_focused = true;
		result = Emu.BootGame(path);
	});

	if (result != game_boot_result::no_errors)
	{
		if (error && error_size > 0)
		{
			const std::string text = s_missing_firmware || result == game_boot_result::firmware_missing
				? std::string("The PS3 system software is not installed. Install it with RPCS3 (File > Install Firmware) and try again.")
				: fmt::format("RPCS3 could not start the game (%s).", result);
			std::snprintf(error, error_size, "%s", text.c_str());
		}
		return 0;
	}

	return 1;
}

int rp_progress(char* what, int what_size, int* done, int* total)
{
	const std::string text = g_progr_text.operator std::string();

	// Modules of the current job if it counts them, else files
	const bool modules = g_progr_ptotal != 0;
	const u32 all = modules ? +g_progr_ptotal : +g_progr_ftotal;
	const u32 ready = modules ? +g_progr_pdone : +g_progr_fdone;

	if (text.empty() && !all)
	{
		return 0;
	}

	if (what && what_size > 0)
	{
		std::snprintf(what, what_size, "%s", text.c_str());
	}

	if (done) *done = static_cast<int>(std::min(ready, all));
	if (total) *total = static_cast<int>(all);
	return 1;
}

int rp_read_audio(int16_t* out, int frames)
{
	std::shared_ptr<embed_audio> audio;
	{
		std::lock_guard lock(s_audio_mutex);
		audio = s_audio.lock();
	}
	return audio && frames > 0 ? audio->read(out, frames) : 0;
}

void rp_set_paused(int paused)
{
	emu_main().run([paused]
	{
		if (paused)
		{
			Emu.Pause(false, false);
		}
		else
		{
			Emu.Resume();
		}
	});
}

int rp_is_running(void)
{
	return !Emu.IsStopped(true);
}

void rp_stop(void)
{
	s_video_user = nullptr;
	emu_main().run([] { Emu.Kill(false); });

	// Stopping finishes on other threads and posts back to ours
	for (int i = 0; i < 1000 && !Emu.IsStopped(true); i++)
	{
		std::this_thread::sleep_for(std::chrono::milliseconds(10));
	}

	s_video = nullptr;

	// As RPCS3 does on quit: without it its object manager aborts while the process exits
	emu_main().run([] { Emu.CleanUp(); });

	// The host is about to exit: do not lose the end of the log
	logs::listener::sync_all();
}
