using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Windowing;
using Windows.System;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Microsoft.Windows.Storage.Pickers;
using ThemeSettings = Microsoft.UI.System.ThemeSettings;
using WinNetworkWorkbench.Core.Services;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.Desktop;

public sealed partial class MainWindow : Window
{
    [System.Runtime.InteropServices.DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetDpiForWindow(nint window);
    private readonly int? _smokePage;
    private bool Smoke => _smokePage.HasValue;
    private readonly CancellationTokenSource _lifetime = new();
    private readonly SettingsStore? _settings;
    private readonly WindowsAdapterInventory? _inventory;
    private readonly PingTopEngine? _ping;
    private readonly MtrEngine? _trace;
    private readonly DispatcherTimer _pulse = new() { Interval = TimeSpan.FromMilliseconds(450) };
    private readonly DesktopTray? _tray;
    private readonly Flyout _quick = new();
    private readonly ThemeSettings? _themeSettings;
    private readonly Microsoft.UI.Dispatching.DispatcherQueue _queue;
    private bool _ready, _closing, _dialog, _reading;
    private bool _writingReport;
    private int _page = -1;
    private static readonly string[] Headings = ["网络概览", "批量 Ping", "路径追踪", "本机端口", "综合诊断", "设置"];

    public MainWindow() : this(null) { }

    internal MainWindow(int? smokePage)
    {
        _smokePage = smokePage;
        _queue = DispatcherQueue;
        InitializeComponent();
        VersionLabel.Text = $"网络工作台  ·  {DisplayVersion.Current}　　WinUI 3 / .NET 10";
        InitializeNavigation();
        Title = Smoke ? DesktopTray.SmokeTitle : DesktopTray.Title;
        var icon = Path.Combine(AppContext.BaseDirectory, "Workbench.ico");
        if (File.Exists(icon)) AppWindow.SetIcon(icon);
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        // AppWindow 的单位是物理像素，XAML 布局按有效像素计算。
        var handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        double scale = Math.Max(1d, GetDpiForWindow(handle) / 96d);
        int Pixels(int dips) => (int)Math.Round(dips * scale);
        int Width(int dips) => Math.Clamp(Pixels(dips), 1, Math.Max(1, area.Width - 36));
        int Height(int dips) => Math.Clamp(Pixels(dips), 1, Math.Max(1, area.Height - 45));
        var size = new SizeInt32(Width(1080), Height(760));
        AppWindow.MoveAndResize(new RectInt32(area.X + (area.Width-size.Width)/2,
            area.Y + (area.Height-size.Height)/2, size.Width, size.Height));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = Width(560);
            presenter.PreferredMinimumHeight = Height(400);
        }
        AppWindow.Closing += (_, args) =>
        {
            if (!_writingReport) return;
            // 保留窗口调度队列，等取消写入并清理临时文件后再关闭。
            args.Cancel = true;
            Shutdown();
        };
        Closed += (_, _) => Shutdown();
        _quick.Closed += (_, _) => _quickPing = null;
        if (Smoke)
        {
            ConfigureSmoke();
            return;
        }

        _settings = new SettingsStore(Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinIPSwitcher.WinUI"));
        _inventory = new WindowsAdapterInventory(_settings);
        _ping = new PingTopEngine(_inventory, _settings.StorageDirectory);
        _trace = new MtrEngine(_inventory);
        _themeSettings = ThemeSettings.CreateForWindowId(AppWindow.Id);
        _tray = new DesktopTray(handle, icon, quick => _queue.TryEnqueue(() =>
        {
            if (_closing) return;
            if (!AppWindow.IsVisible) _adaptersStale = true;
            AppWindow.Show();
            if (AppWindow.Presenter is OverlappedPresenter p && p.State == OverlappedPresenterState.Minimized) p.Restore();
            Activate();
            if (_dialog || !_ready) return;
            if (quick) OpenQuick();
            else if (_page == 0 && !_quick.IsOpen) _ = ReadAdaptersAsync();
        }));
        _tray.InstalledChanged += () => _queue.TryEnqueue(() =>
        {
            if (!_closing) UpdateTrayState();
        });
        UpdateTrayState();
        for (int i=0;i<5;i++)
        {
            int page = i;
            Bind((VirtualKey)((int)VirtualKey.Number1 + page), VirtualKeyModifiers.Control, () => SelectPage(page));
        }
        Bind(VirtualKey.Q, VirtualKeyModifiers.Control, () => _queue.TryEnqueue(() => { if (!_closing && !_dialog) Close(); }));
        Bind(VirtualKey.I, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, OpenQuick);
        Bind(VirtualKey.F5, VirtualKeyModifiers.None, () => Refresh(this, new RoutedEventArgs()));
        _themeSettings.Changed += OnSystemThemeChanged;
        _pulse.Tick += OnPulse;
        _ping.StateChanged += PingChanged;
        _trace.StateChanged += TraceChanged;
    }

    private void UpdateTrayState()
    {
        if (_tray == null) return;
        TrayHide.IsEnabled = _tray.Installed;
        TrayTip.Text = (_tray.Installed ? "左键托盘图标打开工作台，右键查看速览。" : "托盘不可用，窗口将保持可见。") +
            (_tray.KeyBound ? "全局速览快捷键为 Ctrl + Alt + I。" : "全局快捷键不可用，请使用窗口内的速览按钮。");
    }

    private void ConfigureSmoke()
    {
        SmokeNotice.Visibility = Visibility.Visible;
        ToolTipService.SetToolTip(QuickButton, "查看示例网络");
        ToolTipService.SetToolTip(RefreshButton, "刷新示例数据");
        TrayTip.Text = "演示模式不保存设置，不使用托盘或快捷键。";
        SettingsNote.Visibility = Visibility.Collapsed;
        PortsNote.Text = "以下为示例监听地址，可切换协议查看。";
        DiagnosticNote.Text = "以下为合成的自检结果，未读取本机状态或发送回环请求。";
        CheckFooter.Visibility = Visibility.Collapsed;
        ShortcutCard.Visibility = Visibility.Collapsed;
        TrayHide.IsEnabled = Targets.IsEnabled = AddButton.IsEnabled = LoopbackButton.IsEnabled = false;
        TraceTarget.IsEnabled = RunTrace.IsEnabled = RunCheck.IsEnabled = PortQuery.IsEnabled = false;
        TraceTarget.Text = SmokePreview.Trace().TargetInput;
        IP.IsTextSelectionEnabled = Mask.IsTextSelectionEnabled = Gateway.IsTextSelectionEnabled = false;
        DnsLabel.IsTextSelectionEnabled = Online.IsTextSelectionEnabled = Sent.IsTextSelectionEnabled = false;
        Loss.IsTextSelectionEnabled = Mean.IsTextSelectionEnabled = false;
        ShowChecks(["IPv4 网卡   2 张", "IPv4 路由   4 条", "默认出口   有线（示例以太网）",
            "活动隧道   0 个", "本机回环   示例延迟 0.120 ms（未实测）"]);
    }

    private void PingChanged(PingTopSnapshot _) => _pingDirty = _quickDirty = true;
    private void TraceChanged(MtrStateSnapshot _) => _traceDirty = true;

    private void OnPulse(object? sender, object args)
    {
        if (_closing || _dialog) return;
        if (_page == 1 && _pingDirty) PaintPing();
        if (_page == 2 && _traceDirty) PaintTrace();
        if (_quickPing == null || !_quick.IsOpen || _ping == null) return;
        if (Environment.TickCount64 >= _quickExpires) { _quick.Hide(); return; }
        if (!_quickDirty) return;
        _quickDirty = false;
        UpdateQuickPing(_ping.GetSnapshot());
    }

    private void Shutdown()
    {
        if (_closing) return;
        _closing = true;
        _ready = false;
        Root.SizeChanged -= RootSizeChanged;
        _pulse.Stop();
        _pulse.Tick -= OnPulse;
        if (_themeSettings != null) _themeSettings.Changed -= OnSystemThemeChanged;
        if (_ping != null) _ping.StateChanged -= PingChanged;
        if (_trace != null) _trace.StateChanged -= TraceChanged;
        _tray?.Dispose();
        _ping?.Dispose();
        _trace?.Dispose();
        try { _lifetime.Cancel(); }
        catch (AggregateException) { System.Diagnostics.Debug.WriteLine("工作台异常：取消后台任务失败"); }
        finally { _lifetime.Dispose(); }
    }

    private void Bind(VirtualKey key, VirtualKeyModifiers modifiers, Action handler)
    {
        var shortcut = new KeyboardAccelerator { Key = key, Modifiers = modifiers };
        shortcut.Invoked += (_, e) =>
        {
            e.Handled = true;
            if (_ready && !_dialog && !_closing) handler();
        };
        Root.KeyboardAccelerators.Add(shortcut);
    }

    private async void OnLoaded(object sender, RoutedEventArgs e)
    {
        if (_ready || _closing) return;
        var theme = _settings?.Read(d => d.Theme) ?? WorkbenchTheme.Light;
        if (!Enum.IsDefined(theme)) theme = WorkbenchTheme.System;
        ThemeBox.SelectedIndex = (int)theme;
        ApplyTheme(theme);
        _wideSidebar = _settings?.Read(settings => settings.WinUiSidebarExpanded) ?? true;
        AdaptSidebar(Root.ActualWidth);
        Root.SizeChanged += RootSizeChanged;
        _ready = true;
        SelectPage(_smokePage ?? 0);
        if (!Smoke) _pulse.Start();
        await ReadAdaptersAsync();
        if (!_closing && _settings?.LoadError is { } error) Notify(error, true);
    }

    private void SelectPage(int page)
    {
        if (!_ready || _dialog || page == _page) return;
        if (_quick.IsOpen) _quick.Hide();
        _page = page;
        MainNavigation.SelectedIndex = page == 5 ? -1 : page;
        SettingsNavigation.SelectedIndex = page == 5 ? 0 : -1;
        var pages = new FrameworkElement[] { Overview, PingPage, TracePage, PortsPage, DiagnosticPage, SettingsPage };
        for (int i=0;i<pages.Length;i++) pages[i].Visibility = i == _page ? Visibility.Visible : Visibility.Collapsed;
        Message.IsOpen = false;
        Scroll.ChangeView(null, 0, null, true);
        Heading.Text = Headings[_page];
        RefreshButton.Visibility = _page < 5 ? Visibility.Visible : Visibility.Collapsed;
        UpdateRefresh();
        switch (_page)
        {
            case 0 when _adaptersStale: _ = ReadAdaptersAsync(); break;
            case 1: PaintPing(); break;
            case 2: PaintTrace(); break;
            case 3: LoadPorts(); break;
        }
    }

    private void UpdateRefresh()
    {
        if (!_closing) RefreshButton.IsEnabled = _page switch
        {
            0 => !_reading, 3 => !_loadingPorts, 4 => !Smoke && !_checking, _ => true
        };
    }

    private async void Refresh(object sender, RoutedEventArgs e)
    {
        if (!_ready || _dialog || !RefreshButton.IsEnabled) return;
        if (_quick.IsOpen) _quick.Hide();
        switch (_page)
        {
            case 0: await ReadAdaptersAsync(); break;
            case 1: PaintPing(); break;
            case 2: PaintTrace(); break;
            case 3: LoadPorts(); break;
            case 4: if (RunCheck.IsEnabled) Diagnose(sender, e); break;
        }
    }

    private void ApplyTheme(WorkbenchTheme theme)
    {
        Root.RequestedTheme = theme switch
        {
            WorkbenchTheme.Dark => ElementTheme.Dark,
            WorkbenchTheme.Light => ElementTheme.Light,
            _ => ElementTheme.Default
        };
        ApplyTitleBarTheme(theme);
    }

    private void OnSystemThemeChanged(ThemeSettings sender, object args) =>
        _queue.TryEnqueue(() =>
        {
            if (!_closing && _settings != null) ApplyTitleBarTheme((WorkbenchTheme)ThemeBox.SelectedIndex);
        });

    private void ApplyTitleBarTheme(WorkbenchTheme theme)
    {
        if (_themeSettings == null || !AppWindowTitleBar.IsCustomizationSupported()) return;

        var titleBar = AppWindow.TitleBar;
        if (theme == WorkbenchTheme.System || _themeSettings.HighContrast)
        {
            titleBar.ResetToDefault();
            return;
        }

        bool dark = theme == WorkbenchTheme.Dark;
        var background = dark ? Rgb(32, 36, 44) : Rgb(243, 247, 251);
        var foreground = dark ? Rgb(250, 250, 252) : Rgb(23, 28, 35);
        var inactiveForeground = dark ? Rgb(167, 173, 185) : Rgb(94, 103, 115);

        titleBar.BackgroundColor = background;
        titleBar.ForegroundColor = foreground;
        titleBar.InactiveBackgroundColor = background;
        titleBar.InactiveForegroundColor = inactiveForeground;
        titleBar.ButtonBackgroundColor = background;
        titleBar.ButtonForegroundColor = foreground;
        titleBar.ButtonInactiveBackgroundColor = background;
        titleBar.ButtonInactiveForegroundColor = inactiveForeground;
        titleBar.ButtonHoverBackgroundColor = dark ? Rgb(54, 60, 70) : Rgb(226, 232, 239);
        titleBar.ButtonHoverForegroundColor = foreground;
        titleBar.ButtonPressedBackgroundColor = dark ? Rgb(67, 73, 84) : Rgb(213, 221, 231);
        titleBar.ButtonPressedForegroundColor = foreground;
    }

    private static Windows.UI.Color Rgb(byte r, byte g, byte b) =>
        Windows.UI.Color.FromArgb(255, r, g, b);

    private void ThemeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_ready || ThemeBox.SelectedIndex < 0) return;
        var theme = (WorkbenchTheme)ThemeBox.SelectedIndex;
        ApplyTheme(theme);
        Attempt(() => _settings?.Update(d => d.Theme = theme));
        _pingDirty = true;
    }
    private void HideToTray(object sender, RoutedEventArgs e)
    {
        if (_closing || _dialog || _tray?.Installed != true) return;
        if (_quick.IsOpen) _quick.Hide();
        AppWindow.Hide();
    }
    private void Quit(object sender, RoutedEventArgs e) { if (!_closing) Close(); }

    private void Notify(string text, bool error=false)
    {
        if (_closing) return;
        Message.Severity = error ? InfoBarSeverity.Warning : InfoBarSeverity.Informational;
        Message.Message = text;
        Message.IsOpen = true;
    }

    private void Attempt(Action action)
    {
        try { action(); } catch (Exception ex) { Notify(ex.Message, true); }
    }

    private static TextBlock Label(string text, double size=14, bool bold=false) => new()
    {
        Text = text, FontSize=size, TextWrapping=TextWrapping.Wrap,
        FontWeight=bold ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
        VerticalAlignment=VerticalAlignment.Center
    };

    private static Border Card(UIElement content) => new()
    {
        Style=(Style)Application.Current.Resources["Surface"], Child=content
    };

    private static Grid Columns(params (FrameworkElement child, double width)[] cells)
    {
        var grid = new Grid { ColumnSpacing = 12 };
        foreach (var (element, width) in cells)
        {
            Grid.SetColumn(element, grid.ColumnDefinitions.Count);
            grid.ColumnDefinitions.Add(new ColumnDefinition
                { Width=width <= 0 ? GridLength.Auto : new GridLength(width, GridUnitType.Star) });
            grid.Children.Add(element);
        }
        return grid;
    }

    private void Copy(string text)
    {
        if (_closing || Smoke || _dialog) return;
        Attempt(() =>
        {
            var data = new DataPackage();
            data.SetText(text);
            Clipboard.SetContent(data);
            Notify("已复制到剪贴板。");
        });
    }

    private async Task SaveFileAsync(string name, string format, Func<CancellationToken, Task<string>> build,
        Func<bool> stillCurrent)
    {
        if (_closing || Smoke || _dialog || !stillCurrent()) return;
        _dialog = true;
        var token = _lifetime.Token;
        try
        {
            Sidebar.IsEnabled = false;
            var content = await build(token);
            if (_closing || !stillCurrent()) return;
            // 仅选择目录，不让系统保存对话框创建文件或询问是否覆盖。
            var picker = new FolderPicker(AppWindow.Id)
            {
                SuggestedStartLocation = PickerLocationId.DocumentsLibrary
            };
            var folder = await picker.PickSingleFolderAsync().AsTask(token);
            if (_closing || folder is null || !stillCurrent()) return;
            var stem = new TextBox
            {
                Header = $"文件名（自动添加 .{format}，同名时请换名）",
                Text = $"{name}-{DateTime.Now:yyyyMMdd-HHmmss}"
            };
            var dialog = new ContentDialog
            {
                XamlRoot = Root.XamlRoot, RequestedTheme = Root.RequestedTheme,
                Title = "新建报告", PrimaryButtonText = "保存", CloseButtonText = "取消",
                Content = new StackPanel { Spacing = 10, Children = { Label(folder.Path), stem } }
            };
            if (await dialog.ShowAsync().AsTask(token) != ContentDialogResult.Primary ||
                _closing || !stillCurrent()) return;
            var path = NewReport.Destination(folder.Path, stem.Text, format);
            _writingReport = true;
            if (await NewReport.WriteAsync(path, content, format == "csv", () => !_closing && stillCurrent(), token))
                Notify($"已保存 {Path.GetFileName(path)}");
        }
        catch (Exception ex) { Notify(ex.Message,true); }
        finally
        {
            bool closeAfterCleanup = _closing && _writingReport;
            _writingReport = false;
            _dialog = false;
            if (!_closing) Sidebar.IsEnabled = true;
            if (closeAfterCleanup) Close();
        }
    }
}
