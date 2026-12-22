// Stands in for Input/pad_thread.cpp: up to four DualShock 3 pads fed by the
// host instead of by RPCS3's own input handlers.
#include "rp_embed.h"

#include "Emu/System.h"
#include "Emu/Io/pad_config.h"
#include "Emu/Cell/PPUModule.h"
#include "Emu/Cell/Modules/cellPad.h"
#include "Input/pad_thread.h"
#include "Input/wiimote_handler.h"
#include "Utilities/Thread.h"

#include <array>
#include <mutex>

extern void pad_state_notify_state_change(usz index, u32 state);

// Normally owned by RPCS3's controller settings window
cfg_input_configurations g_cfg_input_configs;

std::string g_input_config_override;

// No Wii Remotes here
wiimote_device::~wiimote_device() = default;
wiimote_handler::wiimote_handler() = default;
wiimote_handler::~wiimote_handler() = default;
wiimote_handler* wiimote_handler::get_instance()
{
	static wiimote_handler none;
	return &none;
}
std::vector<wiimote_state> wiimote_handler::get_states() { return {}; }

namespace pad
{
	atomic_t<pad_thread*> g_pad_thread = nullptr;
	shared_mutex g_pad_mutex;
	std::string g_title_id;
	atomic_t<bool> g_enabled = true;
	atomic_t<bool> g_reset = false;
	atomic_t<bool> g_started = false;
	atomic_t<bool> g_home_menu_requested = false;
}

namespace
{
	constexpr usz host_ports = 4;

	struct host_pad
	{
		bool plugged = false;
		u32 buttons = 0;
		u8 sticks[4] = {128, 128, 128, 128};
		u8 triggers[2] = {0, 0};
	};

	std::mutex s_mutex;
	std::array<host_pad, host_ports> s_host{};

	// In the order of the RP_ bits
	constexpr std::pair<u32, u32> s_buttons[] =
	{
		{CELL_PAD_BTN_OFFSET_DIGITAL1, CELL_PAD_CTRL_UP},
		{CELL_PAD_BTN_OFFSET_DIGITAL1, CELL_PAD_CTRL_DOWN},
		{CELL_PAD_BTN_OFFSET_DIGITAL1, CELL_PAD_CTRL_LEFT},
		{CELL_PAD_BTN_OFFSET_DIGITAL1, CELL_PAD_CTRL_RIGHT},
		{CELL_PAD_BTN_OFFSET_DIGITAL2, CELL_PAD_CTRL_CROSS},
		{CELL_PAD_BTN_OFFSET_DIGITAL2, CELL_PAD_CTRL_CIRCLE},
		{CELL_PAD_BTN_OFFSET_DIGITAL2, CELL_PAD_CTRL_SQUARE},
		{CELL_PAD_BTN_OFFSET_DIGITAL2, CELL_PAD_CTRL_TRIANGLE},
		{CELL_PAD_BTN_OFFSET_DIGITAL2, CELL_PAD_CTRL_L1},
		{CELL_PAD_BTN_OFFSET_DIGITAL2, CELL_PAD_CTRL_R1},
		{CELL_PAD_BTN_OFFSET_DIGITAL2, CELL_PAD_CTRL_L2},
		{CELL_PAD_BTN_OFFSET_DIGITAL2, CELL_PAD_CTRL_R2},
		{CELL_PAD_BTN_OFFSET_DIGITAL1, CELL_PAD_CTRL_L3},
		{CELL_PAD_BTN_OFFSET_DIGITAL1, CELL_PAD_CTRL_R3},
		{CELL_PAD_BTN_OFFSET_DIGITAL1, CELL_PAD_CTRL_START},
		{CELL_PAD_BTN_OFFSET_DIGITAL1, CELL_PAD_CTRL_SELECT},
		{CELL_PAD_BTN_OFFSET_DIGITAL1, CELL_PAD_CTRL_PS},
	};
}

void rp_set_pad(int port, uint32_t buttons, uint8_t lx, uint8_t ly, uint8_t rx, uint8_t ry, uint8_t l2, uint8_t r2)
{
	if (port < 0 || port >= static_cast<int>(host_ports))
	{
		return;
	}

	std::lock_guard lock(s_mutex);
	s_host[port] = {true, buttons, {lx, ly, rx, ry}, {l2, r2}};
}

pad_thread::pad_thread(void* curthread, void* curwindow, std::string_view title_id)
	: m_curthread(curthread)
	, m_curwindow(curwindow)
{
	pad::g_title_id = title_id;
	pad::g_pad_thread = this;
}

pad_thread::~pad_thread()
{
	pad::g_pad_thread = nullptr;
}

void pad_thread::operator()()
{
	{
		std::lock_guard lock(pad::g_pad_mutex);
		m_info = {0, 0, false};
		m_info.now_connect = 1;

		for (u32 i = 0; i < CELL_PAD_MAX_PORT_NUM; i++)
		{
			auto pad = std::make_shared<Pad>(pad_handler::null, i, CELL_PAD_STATUS_DISCONNECTED,
				CELL_PAD_CAPABILITY_PS3_CONFORMITY | CELL_PAD_CAPABILITY_PRESS_MODE | CELL_PAD_CAPABILITY_HP_ANALOG_STICK | CELL_PAD_CAPABILITY_ACTUATOR,
				CELL_PAD_DEV_TYPE_STANDARD);
			pad->Init(CELL_PAD_STATUS_DISCONNECTED, pad->m_device_capability, CELL_PAD_DEV_TYPE_STANDARD,
				CELL_PAD_PCLASS_TYPE_STANDARD, 0, 0x054C, 0x0268, 50);

			for (const auto& [offset, code] : s_buttons)
			{
				pad->m_buttons.emplace_back(offset, std::vector<std::set<u32>>{}, code);
			}

			pad->m_sticks[0] = AnalogStick(CELL_PAD_BTN_OFFSET_ANALOG_LEFT_X, {}, {});
			pad->m_sticks[1] = AnalogStick(CELL_PAD_BTN_OFFSET_ANALOG_LEFT_Y, {}, {});
			pad->m_sticks[2] = AnalogStick(CELL_PAD_BTN_OFFSET_ANALOG_RIGHT_X, {}, {});
			pad->m_sticks[3] = AnalogStick(CELL_PAD_BTN_OFFSET_ANALOG_RIGHT_Y, {}, {});

			pad->m_sensors[0] = AnalogSensor(CELL_PAD_BTN_OFFSET_SENSOR_X, 0, 0, 0, DEFAULT_MOTION_X);
			pad->m_sensors[1] = AnalogSensor(CELL_PAD_BTN_OFFSET_SENSOR_Y, 0, 0, 0, DEFAULT_MOTION_Y);
			pad->m_sensors[2] = AnalogSensor(CELL_PAD_BTN_OFFSET_SENSOR_Z, 0, 0, 0, DEFAULT_MOTION_Z);
			pad->m_sensors[3] = AnalogSensor(CELL_PAD_BTN_OFFSET_SENSOR_G, 0, 0, 0, DEFAULT_MOTION_G);
			m_pads[i] = pad;
		}
	}

	pad::g_started = true;

	while (thread_ctrl::state() != thread_state::aborting)
	{
		// Told to the game once the lock is released: the notification takes it
		u32 changed = 0;

		{
			std::lock_guard lock(pad::g_pad_mutex);
			std::lock_guard host_lock(s_mutex);
			u32 connected = 0;

			for (u32 i = 0; i < host_ports; i++)
			{
				const host_pad& host = s_host[i];
				Pad& pad = *m_pads[i];
				const bool plugged = i == 0 || host.plugged;

				if (plugged != !!(pad.m_port_status & CELL_PAD_STATUS_CONNECTED))
				{
					pad.m_port_status = CELL_PAD_STATUS_ASSIGN_CHANGES | (plugged ? CELL_PAD_STATUS_CONNECTED : 0);
					changed |= 1u << i;
				}

				connected += plugged;

				for (usz b = 0; b < pad.m_buttons.size(); b++)
				{
					const bool pressed = host.buttons & (1u << b);
					u16 value = pressed ? 255 : 0;
					if ((1u << b) == RP_L2) value = host.triggers[0];
					if ((1u << b) == RP_R2) value = host.triggers[1];
					pad.m_buttons[b].m_pressed = value > 0;
					pad.m_buttons[b].m_value = value;
				}

				for (u32 axis = 0; axis < 4; axis++)
				{
					pad.m_sticks[axis].m_value = host.sticks[axis];
				}

				// The game reads this copy, not the values above
				pad.m_buttons_external.resize(pad.m_buttons.size());

				for (usz b = 0; b < pad.m_buttons.size(); b++)
				{
					const Button& from = pad.m_buttons[b];
					ButtonExternal& to = pad.m_buttons_external[b];
					to.m_offset = from.m_offset;
					to.m_outKeyCode = from.m_outKeyCode;
					to.m_value = from.m_value;
					to.m_pressed = from.m_pressed;
				}

				for (u32 axis = 0; axis < 4; axis++)
				{
					pad.m_sticks_external[axis].m_offset = pad.m_sticks[axis].m_offset;
					pad.m_sticks_external[axis].m_value = pad.m_sticks[axis].m_value;
				}
			}

			m_info.now_connect = connected;
		}

		for (u32 i = 0; i < host_ports; i++)
		{
			if (changed & (1u << i))
			{
				pad_state_notify_state_change(i, (m_pads[i]->m_port_status & CELL_PAD_STATUS_CONNECTED) ? CELL_PAD_STATUS_CONNECTED : CELL_PAD_STATUS_DISCONNECTED);
			}
		}

		thread_ctrl::wait_for(1000);
	}

	pad::g_started = false;
}

void pad_thread::SetRumble(u32, u8, u8) {}
void pad_thread::SetIntercepted(bool intercepted) { m_info.ignore_input = intercepted; }
s32 pad_thread::AddLddPad() { return -1; }
void pad_thread::UnregisterLddPad(u32) {}
void pad_thread::open_home_menu() {}
void pad_thread::set_target_window(void*) {}
std::shared_ptr<PadHandlerBase> pad_thread::GetHandler(pad_handler) { return nullptr; }
void pad_thread::InitPadConfig(cfg_pad&, pad_handler, std::shared_ptr<PadHandlerBase>&) {}
