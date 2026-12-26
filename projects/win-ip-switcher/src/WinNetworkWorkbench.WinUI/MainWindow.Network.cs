using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;

namespace WinNetworkWorkbench.Desktop;

public sealed partial class MainWindow
{
    private AdapterService? Selected => Interfaces.SelectedItem as AdapterService;
    private IReadOnlyList<AdapterService> _adapters = [];
    private DefaultExit _exit = DefaultExit.Absent();

    private Task? _refresh;
    private bool _adaptersStale;
    private Button? _quickPing;
    private volatile bool _quickDirty;
    private long _quickExpires;

    private Task ReadAdaptersAsync() =>
        _closing || _dialog ? Task.CompletedTask :
        _refresh is { IsCompleted: false } ? _refresh : _refresh = RefreshUntilCurrentAsync();

    private async Task RefreshUntilCurrentAsync()
    {
        // 恢复窗口前启动的读取可能仍在进行。丢弃旧结果，所有调用方共用补读任务。
        do
        {
            _adaptersStale = false;
            await RefreshAdaptersAsync();
        } while (!_closing && !_dialog && _adaptersStale);
    }

    private (IReadOnlyList<AdapterService>, DefaultExit, int) ReadNetwork(CancellationToken token)
    {
        var inventory = _inventory ?? throw new InvalidOperationException();
        token.ThrowIfCancellationRequested();
        var adapters = inventory.EnumerateAdapters();
        token.ThrowIfCancellationRequested();
        var exit = inventory.ReadDefaultExit();
        token.ThrowIfCancellationRequested();
        return (adapters, exit, inventory.EnumerateTunnels().Count);
    }

    private async Task RefreshAdaptersAsync()
    {
        _reading = true;
        try
        {
            CopyAddressButton.IsEnabled = NewPreset.IsEnabled = Interfaces.IsEnabled = false;
            PresetList.IsHitTestVisible = false;
            UpdateRefresh();
            var token = _lifetime.Token;
            var (adapters, exit, tunnels) = Smoke ? SmokePreview.Network()
                : await Task.Run(() => ReadNetwork(token), token);
            if (_closing || _adaptersStale) return;
            var current = Selected?.Id;
            _adapters = adapters;
            _exit = exit;
            ExitTitle.Text = exit.DisplayLabel;
            var count = adapters.Count(UiBoundary.LinkUp);
            string protection = exit.IsTunnel || tunnels != 0
                ? "隧道已连接，底层网卡保持只读" : "网络配置只读";
            var updated = Smoke ? "示例数据" : $"{DateTime.Now:HH:mm:ss} 更新";
            ExitSummary.Text = $"{count} / {adapters.Count} 个接口已连接     ·     {protection}     ·     {updated}";
            Interfaces.ItemsSource = adapters;
            Interfaces.SelectedItem = adapters.FirstOrDefault(n => n.Id == current)
                ?? adapters.FirstOrDefault(n => n.RunningIPv4 != null) ?? adapters.FirstOrDefault();
            DrawNetwork();
        }
        catch (Exception ex)
        {
            if (_closing || _adaptersStale) return;
            _adapters = [];
            _exit = DefaultExit.Absent();
            Interfaces.ItemsSource = null;
            Interfaces.SelectedItem = null;
            DrawNetwork();
            ExitTitle.Text = "未刷新 · 无法读取网络";
            ExitSummary.Text = "请点击刷新重试。";
            Notify(ex.Message, true);
        }
        finally
        {
            _reading = false;
            if (!_closing)
            {
                Interfaces.IsEnabled = _adapters.Count > 0;
                PresetList.IsHitTestVisible = true;
                UpdateRefresh();
            }
        }
    }

    private void InterfaceChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_ready && !_reading) DrawNetwork();
    }
    private void DrawNetwork()
    {
        var nic = Selected;
        var (state, run) = UiBoundary.NetworkState(nic);
        string medium = nic?.IsWiFi == true ? "Wi-Fi" : nic?.UsbProduct != null ? "USB 有线" : "以太网";
        AdapterLabel.Text = nic == null ? "未检测到支持 IPv4 的接口" :
            $"{medium}   ·   {state}   ·   {(nic.Config.IsDhcp ? "DHCP" : nic.Config.IsManual ? "静态地址" : "未知配置")}";
        IP.Text = run?.Address ?? "—";
        Mask.Text = run?.SubnetMask ?? "—";
        Gateway.Text = string.IsNullOrEmpty(run?.Gateway) ? "—" : run.Gateway;
        DnsLabel.Text = nic == null ? "" : nic.Description + "\nDNS    " +
            (nic.Current.DnsServers is { Count: > 0 } servers ? string.Join("   /   ",servers) : "—");
        if (nic?.PendingStaticIPv4 is {} pending)
            DnsLabel.Text += "\n待生效的静态配置    " + pending.SummaryText;
        ToolTipService.SetToolTip(IP, IP.Text);
        CopyAddressButton.IsEnabled = !Smoke && run != null;
        NewPreset.IsEnabled = nic != null && _settings is { LoadError: null };
        PresetList.Children.Clear();
        if (nic == null) return;
        if (_settings == null || _settings.LoadError != null)
        {
            PresetList.Children.Add(Card(Label(_settings?.LoadError ?? "演示模式不读取或保存本地预设。")));
            return;
        }
        var presets = _settings.Read(d => d.SavedIPv4Presets.Where(p =>
            string.Equals(p.ServiceId, nic.Id, StringComparison.OrdinalIgnoreCase)).ToArray());
        foreach (var p in presets)
        {
            var info = new StackPanel { Spacing = 4 };
            info.Children.Add(Label(p.Name,15,true));
            info.Children.Add(Label($"{p.Address}   /   {p.Mask}   ·   {(string.IsNullOrEmpty(p.Router) ? "无网关" : p.Router)}",13));
            var copy = new Button { Content="复制" };
            copy.Click += (_,_) => { if (!_reading && Selected == nic) Copy($"{p.Address}\t{p.Mask}\t{p.Router}"); };
            var edit = new Button { Content="编辑" };
            edit.Click += async (_,_) => await EditPreset(nic, p);
            var remove = new Button { Content="删除" };
            remove.Click += async (_,_) => await RemovePreset(p);
            PresetList.Children.Add(Card(Columns((info,1),(copy,0),(edit,0),(remove,0))));
        }
        if (presets.Length == 0)
            PresetList.Children.Add(Card(Label("此接口暂无预设。保存到本地后可查看、编辑或复制，系统配置保持不变。")));
    }

    private void CopyAddress(object sender, RoutedEventArgs e)
    {
        if (_ready && Selected is { RunningIPv4: { } v4 } nic) _ = CopyCurrentAsync(nic, v4.Address);
    }

    private async void CreatePreset(object sender, RoutedEventArgs e)
    {
        if (Selected is {} nic) await EditPreset(nic,null);
    }

    private async Task EditPreset(AdapterService nic, IPv4Preset? existing)
    {
        if (!_ready || _dialog || _reading || _adaptersStale || _settings == null || Selected != nic) return;
        _dialog = true;
        try
        {
            var inputs = new StackPanel { Spacing=12, MinWidth=340 };
            TextBox Field(string header,string value)
            {
                var box=new TextBox { Header=header, Text=value, MaxLength=80 };
                inputs.Children.Add(box);
                return box;
            }
            var name=Field("预设名称", existing?.Name ?? "");
            var address=Field("IPv4 地址", existing?.Address ?? nic.RunningIPv4?.Address ?? "");
            var mask=Field("子网掩码", existing?.Mask ?? nic.RunningIPv4?.SubnetMask ?? "255.255.255.0");
            var router=Field("默认网关（选填）", existing?.Router ?? nic.RunningIPv4?.Gateway ?? "");
            var feedback=Label("仅保存在此版本的本地配置中，网卡不会改变。",13);
            inputs.Children.Add(feedback);
            var dialog = new ContentDialog
            {
                XamlRoot=Root.XamlRoot, RequestedTheme=Root.RequestedTheme, Content=inputs,
                Title=(existing is null ? "新建预设 · " : "编辑预设 · ")+nic.DisplayName,
                PrimaryButtonText="保存到本地", CloseButtonText="取消"
            };
            dialog.PrimaryButtonClick += (_,args) =>
            {
                if (_closing) { args.Cancel = true; return; }
                try
                {
                    if (existing is null)
                        _settings.SavePreset(nic.Id,nic.RecoveryKey,name.Text,address.Text,mask.Text,router.Text);
                    else
                        _settings.EditPreset(existing.Id,name.Text,address.Text,mask.Text,router.Text);
                }
                catch (Exception ex) { feedback.Text=ex.Message; args.Cancel=true; }
            };
            if (await dialog.ShowAsync().AsTask(_lifetime.Token) == ContentDialogResult.Primary && !_closing)
            {
                DrawNetwork();
                Notify("预设已保存，网卡配置未更改。");
            }
        }
        catch (Exception ex) { Notify(ex.Message,true); }
        finally { _dialog=false; }
    }

    private async Task RemovePreset(IPv4Preset p)
    {
        if (!_ready || _dialog || _reading || _settings is not { LoadError: null } ||
            !string.Equals(Selected?.Id, p.ServiceId, StringComparison.OrdinalIgnoreCase)) return;
        _dialog = true;
        try
        {
            var ask = new ContentDialog { XamlRoot=Root.XamlRoot, RequestedTheme=Root.RequestedTheme,
                Title="删除本地预设？", Content=$"{Selected?.DisplayName} · {p.Name}\n{p.Address} / {p.Mask}",
                PrimaryButtonText="删除", CloseButtonText="取消" };
            if (await ask.ShowAsync().AsTask(_lifetime.Token) == ContentDialogResult.Primary && !_closing)
            {
                var matches = _settings.Read(d => d.SavedIPv4Presets.Where(item =>
                    string.Equals(item.Id, p.Id, StringComparison.OrdinalIgnoreCase)).Take(2).ToArray());
                if (string.IsNullOrWhiteSpace(p.Id) || matches.Length != 1 || matches[0] != p)
                {
                    Notify("预设已变化或标识重复，未删除。请刷新后核对。", true);
                    return;
                }
                _settings.DeletePreset(p.Id);
                DrawNetwork();
            }
        }
        catch (Exception ex) { Notify(ex.Message,true); }
        finally { _dialog=false; }
    }

    private void ShowQuick(object sender, RoutedEventArgs e) => OpenQuick();
    private async Task CopyCurrentAsync(AdapterService source, string address)
    {
        if (!_ready || Smoke || _reading || _dialog) return;
        await ReadAdaptersAsync();
        if (_closing || _dialog) return;
        if (_adapters.Any(n => n.MatchesIdentity(source) && UiBoundary.LinkUp(n) && n.RunningIPv4?.Address == address))
            Copy(address);
        else Notify("接口地址已变化或未刷新，未复制。请重新查看。", true);
    }

    private async void OpenQuick()
    {
        if (!_ready || _dialog) return;
        if (_quick.IsOpen) { _quick.Hide(); return; }
        var layout = new StackPanel { Width=295, Spacing=12, RequestedTheme=Root.RequestedTheme };
        layout.Children.Add(Label("网络速览",19,true));
        var status = Label("正在刷新…",14,true);
        layout.Children.Add(status);
        _quick.Content = layout;
        try { _quick.ShowAt(QuickButton); }
        catch (Exception ex) { Notify(ex.Message, true); return; }
        await ReadAdaptersAsync();
        if (_closing || _dialog || _quick.Content != layout || (!Smoke && !_quick.IsOpen)) return;
        // 速览不持续轮询网卡。过期后关闭，复制时仍须重新核对身份和地址。
        _quickExpires = Environment.TickCount64 + 30000;
        _quickDirty = false;
        status.Text = _adapters.Count == 0 ? "未刷新或无可用接口" : _exit.DisplayLabel;
        foreach (var nic in _adapters)
        {
            var (state, run) = UiBoundary.NetworkState(nic);
            var text = run?.Address;
            var copy = new Button { Content = text ?? state, IsEnabled=!Smoke && text != null };
            copy.Click += async (_,_) =>
            {
                if (_closing || _quick.Content != layout || !_quick.IsOpen) return;
                _quick.Hide();
                if (text != null) await CopyCurrentAsync(nic, text);
            };
            layout.Children.Add(Columns((Label(nic.DisplayName),1),(copy,0)));
        }
        _quickPing = new Button { HorizontalAlignment=HorizontalAlignment.Stretch };
        UpdateQuickPing(_ping?.GetSnapshot() ?? SmokePreview.Ping());
        _quickPing.Click += (_,_) => { if (!_closing) { _quick.Hide(); SelectPage(1); } };
        layout.Children.Add(_quickPing);
    }

    private void UpdateQuickPing(PingTopSnapshot snapshot)
    {
        if (_quickPing == null) return;
        _quickPing.Content = UiBoundary.QuickPingText(snapshot);
    }
}
