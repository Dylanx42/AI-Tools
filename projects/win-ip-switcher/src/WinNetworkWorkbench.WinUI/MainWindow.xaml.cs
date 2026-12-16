using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Windowing;
using Windows.System;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.Storage.Pickers;
using ThemeSettings = Microsoft.UI.System.ThemeSettings;
using WinNetworkWorkbench.Core.Services;
using WinNetworkWorkbench.Core.Models;
using System.Text;

namespace WinNetworkWorkbench.Desktop;

public sealed partial class MainWindow : Window
{
    private readonly SettingsStore _settings = new(Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "WinIPSwitcher.WinUI"));
    private readonly WindowsAdapterInventory _inventory;
    private readonly PingTopEngine _ping;
    private readonly MtrEngine _trace;
    private readonly DispatcherTimer _pulse = new() { Interval = TimeSpan.FromMilliseconds(450) };
    private readonly DesktopTray _tray;
    private readonly Flyout _quick = new();
    private readonly ThemeSettings _themeSettings;
    private bool _ready, _closing, _dialog, _reading;
    private int _page;
    private static readonly string[] Headings = ["网络概览", "批量 Ping", "路径追踪", "本机端口", "综合诊断", "设置"];

    public MainWindow()
    {
        _inventory = new WindowsAdapterInventory(_settings);
        _ping = new PingTopEngine(_inventory, _settings.StorageDirectory);
        _trace = new MtrEngine(_inventory);
        InitializeComponent();
        _themeSettings = ThemeSettings.CreateForWindowId(AppWindow.Id);
        Title = DesktopTray.Title;
        var icon = Path.Combine(AppContext.BaseDirectory, "Workbench.ico");
        if (File.Exists(icon)) AppWindow.SetIcon(icon);
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        var size = new SizeInt32(Math.Min(area.Width - 36, 1170), Math.Min(area.Height - 45, 838));
        AppWindow.MoveAndResize(new RectInt32(area.X + (area.Width-size.Width)/2,
            area.Y + (area.Height-size.Height)/2, size.Width, size.Height));
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.PreferredMinimumWidth = Math.Min(area.Width, 770);
            presenter.PreferredMinimumHeight = Math.Min(area.Height, 540);
        }
        var handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        _tray = new DesktopTray(handle, icon, quick => DispatcherQueue.TryEnqueue(() =>
        {
            if (_closing) return;
            AppWindow.Show();
            if (AppWindow.Presenter is OverlappedPresenter p && p.State == OverlappedPresenterState.Minimized) p.Restore();
            Activate();
            if (quick && !_dialog) OpenQuick();
        }));
        TrayHide.IsEnabled = _tray.Installed;
        TrayTip.Text = (_tray.Installed ? "左键托盘图标打开工作台，右键查看速览。" : "托盘不可用，窗口将保持可见。") +
            (_tray.KeyBound ? "全局速览快捷键为 Ctrl + Alt + I。" : "全局快捷键已被占用，可使用窗口内的速览按钮。");
        for (int i=0;i<5;i++)
        {
            int page = i;
            Bind((VirtualKey)((int)VirtualKey.Number1 + page), VirtualKeyModifiers.Control,
                () => Nav.SelectedItem = Nav.MenuItems[page]);
        }
        Bind(VirtualKey.Q, VirtualKeyModifiers.Control, () => DispatcherQueue.TryEnqueue(Close));
        Bind(VirtualKey.I, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, OpenQuick);
        Bind(VirtualKey.F5, VirtualKeyModifiers.None, () => Refresh(this, new RoutedEventArgs()));
        Nav.DisplayModeChanged += (_, _) => SetFooter();
        _themeSettings.Changed += OnSystemThemeChanged;
        _pulse.Tick += (_, _) =>
        {
            if (_closing) return;
            if (_page == 1 && (_ping.IsMonitoring || _pingDirty)) PaintPing();
            if (_page == 2 && (_trace.IsRunning || _traceDirty)) PaintTrace();
        };
        _ping.StateChanged += _ => _pingDirty = true;
        _trace.StateChanged += _ => _traceDirty = true;
        Closed += (_, _) =>
        {
            _closing = true;
            _themeSettings.Changed -= OnSystemThemeChanged;
            _pulse.Stop();
            _tray.Dispose();
            _ping.Dispose();
            _trace.Dispose();
        };
    }

    private void Bind(VirtualKey key, VirtualKeyModifiers modifiers, Action handler)
    {
        var shortcut = new KeyboardAccelerator { Key = key, Modifiers = modifiers };
        shortcut.Invoked += (_, e) =>
        {
            e.Handled = true;
            if (!_dialog && !_closing) handler();
        };
        Root.KeyboardAccelerators.Add(shortcut);
    }

    private void SetFooter() => Footer.Visibility = Nav.DisplayMode == NavigationViewDisplayMode.Expanded
        ? Visibility.Visible : Visibility.Collapsed;

    private async void OnLoaded(object sender, RoutedEventArgs e)
    {
        if (_ready) return;
        var theme = _settings.Read(d => d.Theme);
        ThemeBox.SelectedIndex = (int)theme;
        ApplyTheme(theme);
        _ready = true;
        Nav.SelectedItem = Nav.MenuItems[0];
        SetFooter();
        _pulse.Start();
        await ReadAdaptersAsync();
    }

    private void Navigate(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (!_ready) return;
        if (args.IsSettingsSelected) _page = 5;
        else if (args.SelectedItem is NavigationViewItem item && int.TryParse(item.Tag?.ToString(), out int tab)) _page=tab;
        else return;
        var pages = new FrameworkElement[] { Overview, PingPage, TracePage, PortsPage, DiagnosticPage, SettingsPage };
        for (int i=0;i<pages.Length;i++) pages[i].Visibility = i == _page ? Visibility.Visible : Visibility.Collapsed;
        Message.IsOpen = false;
        Scroll.ChangeView(null, 0, null, true);
        Heading.Text = Headings[_page];
        RefreshButton.Visibility = _page < 5 ? Visibility.Visible : Visibility.Collapsed;
        switch (_page)
        {
            case 1: PaintPing(); break;
            case 2: PaintTrace(); break;
            case 3: LoadPorts(); break;
        }
    }

    private async void Refresh(object sender, RoutedEventArgs e)
    {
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
        DispatcherQueue.TryEnqueue(() =>
        {
            if (!_closing) ApplyTitleBarTheme(_settings.Read(settings => settings.Theme));
        });

    private void ApplyTitleBarTheme(WorkbenchTheme theme)
    {
        if (!AppWindowTitleBar.IsCustomizationSupported()) return;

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
        Attempt(() => _settings.Update(d => d.Theme = theme));
        _pingDirty = true;
    }
    private void HideToTray(object sender, RoutedEventArgs e)
    {
        if (_tray.Installed) AppWindow.Hide();
    }
    private void Quit(object sender, RoutedEventArgs e) => Close();

    private void Notify(string text, bool error=false)
    {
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
        Attempt(() =>
        {
            var data = new DataPackage();
            data.SetText(text);
            Clipboard.SetContent(data);
            Notify("已复制到剪贴板。");
        });
    }

    private async Task SaveFileAsync(string name, string format, string content)
    {
        if (_dialog) return;
        _dialog = true;
        try
        {
            var picker = new FileSavePicker
            {
                SuggestedFileName = $"{name}-{DateTime.Now:yyyyMMdd-HHmmss}",
                SuggestedStartLocation = PickerLocationId.DocumentsLibrary
            };
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
            picker.FileTypeChoices.Add(format.ToUpperInvariant(), new List<string> { "." + format });
            var file = await picker.PickSaveFileAsync();
            if (file is null) return;
            await File.WriteAllTextAsync(file.Path, content, new UTF8Encoding(format == "csv"));
            Notify($"已保存 {file.Name}");
        }
        catch (Exception ex) { Notify(ex.Message,true); }
        finally { _dialog = false; }
    }
}
