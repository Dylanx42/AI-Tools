using System.Runtime.InteropServices;
using Microsoft.Win32;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.App;

public static class NativeWindowHelper
{
    private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
    private const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
    private const int DWMWCP_ROUND = 2;

    public static bool IsSystemDarkMode()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(
                @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", false);
            if (key?.GetValue("AppsUseLightTheme") is int v)
                return v == 0;
        }
        catch { }
        return false;
    }

    public static bool ResolveEffectiveDark(WorkbenchTheme theme) => theme switch
    {
        WorkbenchTheme.Dark => true,
        WorkbenchTheme.Light => false,
        _ => IsSystemDarkMode()
    };

    public static void ApplyTitleBarTheme(IntPtr hwnd, WorkbenchTheme theme)
    {
        if (hwnd == IntPtr.Zero) return;
        int dark = ResolveEffectiveDark(theme) ? 1 : 0;
        DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref dark, sizeof(int));
    }

    public static void ApplyRoundedCorners(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return;
        int pref = DWMWCP_ROUND;
        DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, ref pref, sizeof(int));
    }

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);
}

public sealed class GlobalHotkeyMessageWindow : NativeWindow, IDisposable
{
    private const int WM_HOTKEY = 0x0312;
    private const int HOTKEY_ID = 0x4E57;
    private const uint MOD_ALT = 0x0001;
    private const uint MOD_CONTROL = 0x0002;
    private const uint MOD_NOREPEAT = 0x4000;

    private bool _registered;
    public event Action? HotkeyPressed;

    public GlobalHotkeyMessageWindow()
    {
        CreateHandle(new CreateParams());
    }

    public bool ApplyShortcut(GlobalShortcutChoice choice)
    {
        Unregister();
        if (choice == GlobalShortcutChoice.Disabled) return true;

        uint vk = choice switch
        {
            GlobalShortcutChoice.CtrlAltI => (uint)Keys.I,
            GlobalShortcutChoice.CtrlAltJ => (uint)Keys.J,
            GlobalShortcutChoice.CtrlAltK => (uint)Keys.K,
            _ => (uint)Keys.I
        };

        _registered = RegisterHotKey(Handle, HOTKEY_ID, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, vk);
        return _registered;
    }

    public void Unregister()
    {
        if (_registered && Handle != IntPtr.Zero)
        {
            UnregisterHotKey(Handle, HOTKEY_ID);
            _registered = false;
        }
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_HOTKEY && m.WParam.ToInt32() == HOTKEY_ID)
        {
            HotkeyPressed?.Invoke();
        }
        base.WndProc(ref m);
    }

    public void Dispose()
    {
        Unregister();
        if (Handle != IntPtr.Zero) DestroyHandle();
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UnregisterHotKey(IntPtr hWnd, int id);
}
