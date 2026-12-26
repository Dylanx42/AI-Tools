using System.Runtime.InteropServices;

namespace WinNetworkWorkbench.Desktop;

// Keep the icon and shortcut scoped to this window. No service, logon task or shell extension.
internal sealed class DesktopTray : IDisposable
{
    private const uint Callback = 0x8000 + 0x31, ActivateMessage = 0x8000 + 0x32, Hotkey = 0x4A35;
    public const string SmokeTitle = "网络工作台 · WinUI 3";
    public const string Title = SmokeTitle + "（只读预览）";
    private const string ActivationProperty = "WinNetworkWorkbench.WinUI3.ActivationTarget";
    private readonly nint _hwnd;
    private readonly Action<bool> _show;
    private readonly SubclassProc _handler;
    private readonly uint _taskbarCreated = RegisterWindowMessageW("TaskbarCreated");
    private IconData _icon;
    private bool _hook;
    public bool Installed { get; private set; }
    public event Action? InstalledChanged;
    public bool KeyBound { get; private set; }

    public DesktopTray(nint hwnd, string iconPath, Action<bool> show)
    {
        _hwnd = hwnd;
        _show = show;
        _handler = Dispatch;
        _hook = SetWindowSubclass(hwnd, _handler, 1, 0);
        if (!_hook) return;
        if (!SetPropW(hwnd, ActivationProperty, 1)) return;
        _icon = new IconData
        {
            Size = (uint)Marshal.SizeOf<IconData>(), Hwnd = hwnd, Id = 1, Flags = 7, CallbackMessage = Callback,
            Icon = LoadImageW(0, iconPath, 1, 0, 0, 0x10 | 0x40), Tip = Title,
            Body = "", Caption = ""
        };
        if (_icon.Icon != 0) Installed = Shell_NotifyIconW(0, ref _icon);
        KeyBound = RegisterHotKey(hwnd, Hotkey, 0x4003, 0x49);
    }

    public static void ShowExisting()
    {
        // 只唤回已安装消息回调的正式窗口，跳过同名窗口。
        nint h = 0;
        while ((h = FindWindowExW(0, h, null, Title)) != 0)
        {
            if (GetPropW(h, ActivationProperty) != 1) continue;
            PostMessageW(h, ActivateMessage, 0, 0);
            return;
        }
    }

    private nint Dispatch(nint hwnd, uint msg, nuint wp, nint lp, nuint id, nuint data)
    {
        if (msg == ActivateMessage || (msg == 0x312 && wp == Hotkey))
        {
            _show(msg != ActivateMessage);
            return 0;
        }
        if (msg == Callback)
        {
            if (lp == 0x202 || lp == 0x205) _show(lp == 0x205);
            return 0;
        }
        if (msg != 0 && msg == _taskbarCreated && _icon.Icon != 0)
        {
            bool wasInstalled = Installed;
            Installed = Shell_NotifyIconW(0, ref _icon);
            if (Installed != wasInstalled) InstalledChanged?.Invoke();
            if (!Installed) _show(false);
        }
        return DefSubclassProc(hwnd, msg, wp, lp);
    }

    public void Dispose()
    {
        if (!_hook) return;
        _hook = false;
        RemovePropW(_hwnd, ActivationProperty);
        if (KeyBound) UnregisterHotKey(_hwnd, Hotkey);
        if (Installed) Shell_NotifyIconW(2, ref _icon);
        RemoveWindowSubclass(_hwnd, _handler, 1);
        if (_icon.Icon != 0) DestroyIcon(_icon.Icon);
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct IconData
    {
        public uint Size;
        public nint Hwnd;
        public uint Id, Flags, CallbackMessage;
        public nint Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string Tip;
        public uint State, StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=256)] public string Body;
        public uint Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=64)] public string Caption;
        public uint InfoFlags;
        public Guid Guid;
        public nint BalloonIcon;
    }

    private delegate nint SubclassProc(nint h, uint message, nuint wp, nint lp, nuint id, nuint data);
    [DllImport("comctl32.dll")] private static extern bool SetWindowSubclass(nint h, SubclassProc proc, nuint id, nuint data);
    [DllImport("comctl32.dll")] private static extern bool RemoveWindowSubclass(nint h, SubclassProc proc, nuint id);
    [DllImport("comctl32.dll")] private static extern nint DefSubclassProc(nint h, uint msg, nuint wp, nint lp);
    [DllImport("shell32.dll", ExactSpelling=true)] private static extern bool Shell_NotifyIconW(uint action, ref IconData data);
    [DllImport("user32.dll", ExactSpelling=true, CharSet=CharSet.Unicode)] private static extern nint LoadImageW(nint instance, string path, uint type, int cx, int cy, uint flags);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(nint icon);
    [DllImport("user32.dll")] private static extern bool RegisterHotKey(nint h, uint id, uint mod, uint vk);
    [DllImport("user32.dll")] private static extern bool UnregisterHotKey(nint h, uint id);
    [DllImport("user32.dll", ExactSpelling=true, CharSet=CharSet.Unicode)] private static extern uint RegisterWindowMessageW(string name);
    [DllImport("user32.dll", ExactSpelling=true, CharSet=CharSet.Unicode)] private static extern nint FindWindowExW(nint parent, nint after, string? cls, string title);
    [DllImport("user32.dll", ExactSpelling=true, CharSet=CharSet.Unicode)] private static extern bool SetPropW(nint h, string key, nint value);
    [DllImport("user32.dll", ExactSpelling=true, CharSet=CharSet.Unicode)] private static extern nint GetPropW(nint h, string key);
    [DllImport("user32.dll", ExactSpelling=true, CharSet=CharSet.Unicode)] private static extern nint RemovePropW(nint h, string key);
    [DllImport("user32.dll", ExactSpelling=true)] private static extern bool PostMessageW(nint h, uint m, nuint wp, nint lp);
}
