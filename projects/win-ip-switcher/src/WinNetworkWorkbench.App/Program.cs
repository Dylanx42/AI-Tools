using System.Runtime.InteropServices;
using Microsoft.Win32;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Services;

namespace WinNetworkWorkbench.App;

internal static class Program
{
    private const int ATTACH_PARENT_PROCESS = -1;

    [STAThread]
    private static int Main(string[] args)
    {
        // 1. CLI: --self-check (headless diagnostic verification)
        if (args.Any(a => string.Equals(a, "--self-check", StringComparison.OrdinalIgnoreCase)))
        {
            if (Console.IsOutputRedirected)
            {
                using var writer = new StreamWriter(Console.OpenStandardOutput(), new System.Text.UTF8Encoding(false)) { AutoFlush = true };
                return SelfCheckRunner.RunAsync(writer, WorkbenchController.AppVersion).GetAwaiter().GetResult();
            }

            AttachConsole(ATTACH_PARENT_PROCESS);
            try { Console.OutputEncoding = System.Text.Encoding.UTF8; } catch { }
            try
            {
                return SelfCheckRunner.RunAsync(Console.Out, WorkbenchController.AppVersion).GetAwaiter().GetResult();
            }
            finally
            {
                Console.Out.Flush();
            }
        }

        // 2. CLI: --elevated-apply <reqPath> <resPath> (UAC worker mode)
        if (args.Length == 3 && string.Equals(args[0], "--elevated-apply", StringComparison.OrdinalIgnoreCase))
        {
            return ElevatedApplyWorker.RunFromCli(args[1], args[2]);
        }

        // 3. GUI Workbench launch
        ApplicationConfiguration.Initialize();
        using var mutex = new Mutex(true, @"Local\WinNetworkWorkbench_SingleInstance", out bool createdNew);
        if (!createdNew)
        {
            MessageBox.Show(
                "网络工作台已在运行中，请点击系统托盘图标或使用全局快捷键（默认 Ctrl+Alt+I）打开。",
                "IP 快捷设置 · 网络工作台",
                MessageBoxButtons.OK,
                MessageBoxIcon.Information);
            return 0;
        }

        using var ctx = new WorkbenchApplicationContext(args);
        Application.Run(ctx);
        return 0;
    }

    [DllImport("kernel32.dll")]
    private static extern bool AttachConsole(int dwProcessId);
}

internal sealed class WorkbenchApplicationContext : ApplicationContext
{
    private readonly WorkbenchController _controller;
    private readonly WorkbenchHostForm _mainForm;
    private readonly QuickEntryPopupForm _quickPopup;
    private readonly NotifyIcon _trayIcon;
    private readonly GlobalHotkeyMessageWindow _hotkeyWindow;
    private bool _hasAbnormal;
    private bool _hasUnread;

    public WorkbenchApplicationContext(string[] args)
    {
        var uiContext = SynchronizationContext.Current ?? new WindowsFormsSynchronizationContext();
        SynchronizationContext.SetSynchronizationContext(uiContext);

        _controller = new WorkbenchController(
            uiContext: uiContext,
            openMainWindow: (tab, filter) =>
            {
                _quickPopup?.HidePopup();
                _mainForm?.BringToFrontAndSelect(tab, filter);
            },
            toggleQuickEntry: () => _quickPopup?.ToggleAtTray(),
            requestQuit: ExitApplication,
            onThemeChanged: ApplyThemeAll,
            onIconChanged: ApplyIconAll,
            onShortcutChanged: choice => _hotkeyWindow?.ApplyShortcut(choice),
            onTrayBadgeChanged: UpdateTrayStatus,
            dialogOwner: () => _mainForm!);

        _controller.ApplyStartupArgs(args);

        _mainForm = new WorkbenchHostForm(_controller, () => _quickPopup!.ToggleAtTray(), ExitApplication);
        _quickPopup = new QuickEntryPopupForm(_controller);

        _trayIcon = new NotifyIcon
        {
            Visible = true,
            Text = "IP 快捷设置 · 网络工作台",
            Icon = IconFactory.CreateTrayIcon(_controller.Settings.Read(d => d.Icon), false, false),
            ContextMenuStrip = BuildTrayContextMenu()
        };

        _trayIcon.MouseClick += (_, e) =>
        {
            if (e.Button == MouseButtons.Left)
                _quickPopup.ToggleAtTray();
        };
        _trayIcon.DoubleClick += (_, _) =>
        {
            _quickPopup.HidePopup();
            _mainForm.BringToFrontAndSelect(1);
        };

        _hotkeyWindow = new GlobalHotkeyMessageWindow();
        _hotkeyWindow.HotkeyPressed += () => _quickPopup.ToggleAtTray();
        _hotkeyWindow.ApplyShortcut(_controller.Settings.Read(d => d.GlobalShortcut));

        SystemEvents.UserPreferenceChanged += OnSystemPreferenceChanged;

        // Open directly into Batch Ping (Tab 2) on launch, matching macOS 2.5.0 behavior
        _mainForm.Show();
    }

    private ContextMenuStrip BuildTrayContextMenu()
    {
        var menu = new ContextMenuStrip();
        menu.Items.Add("打开网络工作台", null, (_, _) => _mainForm.BringToFrontAndSelect(1));
        menu.Items.Add("打开托盘速览", null, (_, _) => _quickPopup.ToggleAtTray());
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("网络配置 (Ctrl+1)", null, (_, _) => _mainForm.BringToFrontAndSelect(0));
        menu.Items.Add("批量 Ping (Ctrl+2)", null, (_, _) => _mainForm.BringToFrontAndSelect(1));
        menu.Items.Add("路径追踪 (Ctrl+3)", null, (_, _) => _mainForm.BringToFrontAndSelect(2));
        menu.Items.Add("端口检测 (Ctrl+4)", null, (_, _) => _mainForm.BringToFrontAndSelect(3));
        menu.Items.Add("综合诊断 (Ctrl+5)", null, (_, _) => _mainForm.BringToFrontAndSelect(4));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("退出网络工作台 (Ctrl+Q)", null, (_, _) => ExitApplication());
        return menu;
    }

    private void OnSystemPreferenceChanged(object? sender, UserPreferenceChangedEventArgs e)
    {
        if (e.Category == UserPreferenceCategory.General)
        {
            var theme = _controller.Settings.Read(d => d.Theme);
            if (theme == WorkbenchTheme.System)
            {
                _mainForm.BeginInvoke(() => ApplyThemeAll(theme));
            }
        }
    }

    private void ApplyThemeAll(WorkbenchTheme theme)
    {
        _mainForm.ApplyTheme(theme);
        _quickPopup.ApplyTheme(theme);
    }

    private void ApplyIconAll(WorkbenchIconKind icon)
    {
        _mainForm.ApplyIcon(icon);
        RefreshTrayIcon(icon);
    }

    private void UpdateTrayStatus(int abnormalCount, bool monitoring, bool unread)
    {
        bool nextAbnormal = abnormalCount > 0;
        if (nextAbnormal != _hasAbnormal || unread != _hasUnread)
        {
            _hasAbnormal = nextAbnormal;
            _hasUnread = unread;
            RefreshTrayIcon(_controller.Settings.Read(d => d.Icon));
        }

        string tip = monitoring
            ? abnormalCount > 0
                ? $"网络工作台 · 监控中（异常 {abnormalCount}）"
                : "网络工作台 · 批量 Ping 监控中"
            : unread
                ? "网络工作台 · 有新配置结果"
                : "IP 快捷设置 · 网络工作台";
        _trayIcon.Text = tip.Length > 63 ? tip[..63] : tip;
    }

    private void RefreshTrayIcon(WorkbenchIconKind icon)
    {
        var old = _trayIcon.Icon;
        _trayIcon.Icon = IconFactory.CreateTrayIcon(icon, _hasAbnormal, _hasUnread);
        old?.Dispose();
    }

    private void ExitApplication()
    {
        SystemEvents.UserPreferenceChanged -= OnSystemPreferenceChanged;
        _hotkeyWindow.Dispose();
        _trayIcon.Visible = false;
        _trayIcon.Dispose();
        _quickPopup.HidePopup();
        _quickPopup.Dispose();
        _mainForm.AllowCloseAndDispose();
        _controller.Dispose();
        ProcessRegistry.Shared.TerminateAll();
        ExitThread();
    }
}
