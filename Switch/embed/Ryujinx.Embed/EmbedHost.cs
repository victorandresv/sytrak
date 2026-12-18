using Ryujinx.Horizon.Sdk.Account.Types;
using Ryujinx.HLE.HOS.Applets;
using Ryujinx.HLE.HOS.Applets.Controller;
using Ryujinx.HLE.HOS.Applets.SoftwareKeyboard;
using Ryujinx.HLE.UI;
using Ryujinx.Horizon.Sdk.Am.Types;
using Ryujinx.Horizon.Services.Account;
using Ryujinx.Horizon.Services.AppletManager;
using System;
using System.Threading;
using System.Threading.Tasks;

namespace Ryujinx.Embed
{
    /// <summary>The host side of Switch applets. There is no window, so every dialog is answered with a default.</summary>
    internal sealed class EmbedHost : IHostUIHandler
    {
        public IHostUITheme HostUITheme { get; } = new Theme();

        public bool DisplayInputDialog(SoftwareKeyboardUIArgs args, out string userText) { userText = "Ryujinx"; return true; }
        public bool DisplayMessageDialog(string title, string message) => true;
        public bool DisplayMessageDialog(ControllerAppletUIArgs args) => true;
        public bool DisplayCabinetDialog(out string userText) { userText = "Ryujinx"; return true; }
        public void DisplayCabinetMessageDialog() { }
        public bool DisplayErrorAppletDialog(string title, string message, string[] buttonsText, (uint Module, uint Description)? errorCode = null) => true;
        public IDynamicTextInputHandler CreateDynamicTextInputHandler() => new TextInput();
        public UserProfile ShowPlayerSelectDialog() => AccountService.AccountManager.LastOpenedUser;
        public void TakeScreenshot() { }
        public void ExecuteProgram(ProgramSpecifyKind kind, ulong value) => AmService.UserChannelPersistence.ExecuteProgram(kind, value);

        private sealed class Theme : IHostUITheme
        {
            public string FontFamily => "sans-serif";
            public ThemeColor DefaultBackgroundColor => new(1, 0, 0, 0);
            public ThemeColor DefaultForegroundColor => new(1, 1, 1, 1);
            public ThemeColor DefaultBorderColor => new(1, 1, 1, 1);
            public ThemeColor SelectionBackgroundColor => new(1, 1, 1, 1);
            public ThemeColor SelectionForegroundColor => new(1, 0, 0, 0);
        }

        private sealed class TextInput : IDynamicTextInputHandler
        {
            private bool _enabled;
            public event DynamicTextChangedHandler TextChangedEvent;
            public event KeyPressedHandler KeyPressedEvent { add { } remove { } }
            public event KeyReleasedHandler KeyReleasedEvent { add { } remove { } }

            public bool TextProcessingEnabled
            {
                get => Volatile.Read(ref _enabled);
                set
                {
                    Volatile.Write(ref _enabled, value);
                    Task.Run(() => { Thread.Sleep(100); TextChangedEvent?.Invoke("Ryujinx", 7, 7, false); });
                }
            }

            public void SetText(string text, int cursorBegin) { }
            public void SetText(string text, int cursorBegin, int cursorEnd) { }
            public void Dispose() { }
        }
    }
}
