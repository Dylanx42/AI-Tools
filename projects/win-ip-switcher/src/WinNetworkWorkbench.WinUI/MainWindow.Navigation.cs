using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace WinNetworkWorkbench.Desktop;

public sealed partial class MainWindow
{
    private readonly List<TextBlock> _navigationLabels = [];
    private bool? _compactContent;
    private static readonly string[] NavigationIcons =
        ["\uE968", "\uE9D9", "\uE707", "\uE774", "\uE9D5", "\uE713"];

    private void InitializeNavigation()
    {
        for (int page = 0; page < Headings.Length; page++)
        {
            var name = Headings[page];
            var label = new TextBlock
            {
                Text = name,
                Margin = new Thickness(8, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center
            };
            var row = new Grid();
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(48) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.Children.Add(new FontIcon { Glyph = NavigationIcons[page], FontSize = 16 });
            Grid.SetColumn(label, 1);
            row.Children.Add(label);
            _navigationLabels.Add(label);

            var item = new ListViewItem
            {
                Tag = page,
                Content = row,
                MinHeight = 40,
                Padding = new Thickness(0),
                HorizontalContentAlignment = HorizontalAlignment.Stretch
            };
            AutomationProperties.SetName(item, name);
            AutomationProperties.SetAutomationId(item, $"Nav{page}");
            ToolTipService.SetToolTip(item, !Smoke && page < Headings.Length - 1 ? $"{name}  Ctrl+{page + 1}" : name);
            (page < Headings.Length - 1 ? MainNavigation : SettingsNavigation).Items.Add(item);
        }
    }

    private void NavigationChanged(object sender, SelectionChangedEventArgs args)
    {
        if (sender is ListView { SelectedItem: ListViewItem { Tag: int page } })
            SelectPage(page);
    }

    private bool? _narrowWindow;
    private bool _wideSidebar;

    private void RootSizeChanged(object sender, SizeChangedEventArgs args)
    {
        if (!_closing && _ready) AdaptSidebar(args.NewSize.Width);
    }

    private void AdaptSidebar(double windowWidth)
    {
        // 只依据根窗口的可用宽度切换，侧栏本身的收放不会触发往返重排。
        var narrow = windowWidth < 820;
        if (_narrowWindow == narrow) return;
        _narrowWindow = narrow;
        SetSidebarOpen(!narrow && _wideSidebar);
    }

    private void ToggleSidebar(object sender, RoutedEventArgs args)
    {
        if (!_ready || _dialog) return;
        var open = !Sidebar.IsPaneOpen;
        SetSidebarOpen(open);
        if (_narrowWindow == true) return; // 窄窗口临时展开不修改宽窗口偏好。
        _wideSidebar = open;
        Attempt(() => _settings?.Update(settings => settings.WinUiSidebarExpanded = open));
    }

    private void SetSidebarOpen(bool open)
    {
        Sidebar.IsPaneOpen = open;
        var visibility = open ? Visibility.Visible : Visibility.Collapsed;
        SidebarTitle.Visibility = visibility;
        foreach (var label in _navigationLabels) label.Visibility = visibility;
        var action = open ? "收起侧边栏" : "展开侧边栏";
        ToolTipService.SetToolTip(SidebarToggle, action);
        AutomationProperties.SetName(SidebarToggle, action);
    }

    private void ContentSizeChanged(object sender, SizeChangedEventArgs args)
    {
        if (_closing) return;
        var width = args.NewSize.Width;
        var compact = width < 520;
        if (_compactContent == compact) return;
        _compactContent = compact;
        MainContent.Padding = compact ? new Thickness(14, 16, 14, 12) : new Thickness(26, 22, 26, 16);
        PingActions.Orientation = compact ? Orientation.Vertical : Orientation.Horizontal;
        AddressMetrics.RowSpacing = compact ? 10 : 0;
        for (int i = 0; i < AddressMetrics.Children.Count; i++)
        {
            var field = (FrameworkElement)AddressMetrics.Children[i];
            Grid.SetRow(field, compact ? i : 0);
            Grid.SetColumn(field, compact ? 0 : i);
            Grid.SetColumnSpan(field, compact ? 3 : 1);
        }
        PingMetrics.RowSpacing = compact ? 10 : 0;
        for (int i = 0; i < PingMetrics.Children.Count; i++)
        {
            var metric = (FrameworkElement)PingMetrics.Children[i];
            Grid.SetRow(metric, compact ? i / 2 : 0);
            Grid.SetColumn(metric, compact ? i % 2 : i);
            PingMetrics.ColumnDefinitions[i].Width = compact && i >= 2
                ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        }
    }
}
