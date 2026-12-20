using System.Windows;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Threading;
using SD = System.Drawing;
using WF = System.Windows.Forms;

namespace Wortfang;

public partial class App : Application
{
    private const int HotkeyId = 0xB00C;

    public static string DataDir { get; private set; } = "";
    public static AppSettings Settings { get; private set; } = new();
    public static VocabStore Vocab { get; private set; } = new();
    public static Translator Translator { get; private set; } = null!;

    private Mutex? _mutex;
    private EventWaitHandle? _showEvent;
    private HwndSource? _messageWindow;
    private WF.NotifyIcon? _tray;
    private WF.ToolStripMenuItem? _trayOverlayItem;
    private OverlayWindow? _overlay;
    private MainWindow? _main;
    private bool _hotkeyRegistered;

    public static string HotkeyText => FormatHotkey(Settings.HotkeyModifiers, Settings.HotkeyVk);

    public static string FormatHotkey(uint mods, int vk)
    {
        var parts = new List<string>();
        if ((mods & Native.MOD_CONTROL) != 0) parts.Add("Ctrl");
        if ((mods & Native.MOD_ALT) != 0) parts.Add("Alt");
        if ((mods & Native.MOD_SHIFT) != 0) parts.Add("Shift");
        if ((mods & Native.MOD_WIN) != 0) parts.Add("Win");
        var key = KeyInterop.KeyFromVirtualKey(vk);
        string name = key switch
        {
            >= Key.D0 and <= Key.D9 => ((int)(key - Key.D0)).ToString(),
            Key.Oem3 => "`",
            Key.OemMinus => "-",
            Key.OemPlus => "=",
            _ => key.ToString(),
        };
        parts.Add(name);
        return string.Join(" + ", parts);
    }

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        var args = e.Args;

        DataDir = ArgAfter(args, "--data")
                  ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Wortfang");
        Directory.CreateDirectory(DataDir);

        DispatcherUnhandledException += OnUnhandledException;
        Settings = AppSettings.Load();
        Vocab = VocabStore.Load();
        Translator = new Translator();

        if (args.Any(a => a.StartsWith("--test-")))
        {
            int code = await SelfTest.RunAsync(args);
            Translator.Flush();
            Shutdown(code);
            return;
        }

        _mutex = new Mutex(true, "Wortfang.SingleInstance", out bool first);
        if (!first)
        {
            // Already running: ask that copy to show its window, then leave.
            try { EventWaitHandle.OpenExisting("Wortfang.ShowWindow").Set(); } catch { }
            Shutdown();
            return;
        }
        _showEvent = new EventWaitHandle(false, EventResetMode.AutoReset, "Wortfang.ShowWindow");
        new Thread(() =>
        {
            while (_showEvent.WaitOne()) Dispatcher.BeginInvoke(ShowMain);
        })
        { IsBackground = true, Name = "show-window listener" }.Start();

        _messageWindow = new HwndSource(new HwndSourceParameters("WortfangMessages") { ParentWindow = Native.HWND_MESSAGE, WindowStyle = 0 });
        _messageWindow.AddHook(WndProc);

        CreateTray();
        bool ok = RegisterHotkey();
        ShowMain();
        if (!ok) _main?.ShowHotkeyProblem();
    }

    private static string? ArgAfter(string[] args, string name)
    {
        int i = Array.IndexOf(args, name);
        return i >= 0 && i + 1 < args.Length ? args[i + 1] : null;
    }

    private void OnUnhandledException(object sender, DispatcherUnhandledExceptionEventArgs e)
    {
        try { File.AppendAllText(Path.Combine(DataDir, "error.log"), $"{DateTime.Now:s}\n{e.Exception}\n\n"); } catch { }
        e.Handled = true;
    }

    // ───────────────────────── Hotkey ─────────────────────────

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == Native.WM_HOTKEY && wParam.ToInt32() == HotkeyId)
        {
            ToggleOverlay();
            handled = true;
        }
        return IntPtr.Zero;
    }

    public bool RegisterHotkey()
    {
        UnregisterHotkey();
        if (_messageWindow == null) return false;
        _hotkeyRegistered = Native.RegisterHotKey(_messageWindow.Handle, HotkeyId,
            Settings.HotkeyModifiers | Native.MOD_NOREPEAT, (uint)Settings.HotkeyVk);
        if (_trayOverlayItem != null) _trayOverlayItem.Text = $"Open overlay  ({HotkeyText})";
        if (_tray != null) _tray.Text = $"Wortfang: press {HotkeyText} in your game";
        return _hotkeyRegistered;
    }

    public void UnregisterHotkey()
    {
        if (_hotkeyRegistered && _messageWindow != null) Native.UnregisterHotKey(_messageWindow.Handle, HotkeyId);
        _hotkeyRegistered = false;
    }

    // ───────────────────────── Overlay ─────────────────────────

    public void ToggleOverlay()
    {
        if (_overlay != null)
        {
            _overlay.CloseOverlay();
            return;
        }

        Capture cap;
        try
        {
            cap = ScreenCapture.Grab(); // must happen before any of our own windows appear
        }
        catch (Exception ex)
        {
            _tray?.ShowBalloonTip(4000, "Wortfang", "Couldn't capture the screen: " + ex.Message, WF.ToolTipIcon.Warning);
            return;
        }

        _overlay = new OverlayWindow(cap);
        _overlay.Closed += (_, _) => _overlay = null;
        _overlay.Show();
        _overlay.Activate();
    }

    // ───────────────────────── Main window and tray ─────────────────────────

    public void ShowMain()
    {
        if (_main == null)
        {
            _main = new MainWindow();
            _main.Closed += (_, _) => _main = null;
        }
        _main.Show();
        if (_main.WindowState == WindowState.Minimized) _main.WindowState = WindowState.Normal;
        _main.Activate();
    }

    public void NotifyHiddenToTray()
    {
        if (Settings.TrayHintShown) return;
        Settings.TrayHintShown = true;
        Settings.Save();
        _tray?.ShowBalloonTip(5000, "Wortfang is still running",
            $"Press {HotkeyText} in your game to open the overlay. Right-click this icon to quit.", WF.ToolTipIcon.Info);
    }

    private void CreateTray()
    {
        SD.Icon icon;
        try { icon = SD.Icon.ExtractAssociatedIcon(Environment.ProcessPath!) ?? SD.SystemIcons.Application; }
        catch { icon = SD.SystemIcons.Application; }

        var menu = new WF.ContextMenuStrip();
        _trayOverlayItem = new WF.ToolStripMenuItem("Open overlay", null, (_, _) => Dispatcher.BeginInvoke(DelayedOverlay));
        menu.Items.Add(_trayOverlayItem);
        menu.Items.Add("Word list and settings", null, (_, _) => ShowMain());
        menu.Items.Add(new WF.ToolStripSeparator());
        menu.Items.Add("Quit Wortfang", null, (_, _) => Quit());

        _tray = new WF.NotifyIcon { Icon = icon, Visible = true, ContextMenuStrip = menu, Text = "Wortfang" };
        _tray.DoubleClick += (_, _) => ShowMain();
    }

    /// <summary>Opens the overlay after a moment, so a menu or button has time to disappear from the screen first.</summary>
    public async void DelayedOverlay()
    {
        await Task.Delay(350);
        if (_overlay == null) ToggleOverlay();
    }

    public static bool Quitting { get; private set; }

    public void Quit()
    {
        Quitting = true;
        UnregisterHotkey();
        if (_tray != null) { _tray.Visible = false; _tray.Dispose(); _tray = null; }
        Translator.Flush();
        Shutdown();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        if (_tray != null) { _tray.Visible = false; _tray.Dispose(); }
        base.OnExit(e);
    }
}
