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

    private Task ReadAdaptersAsync() =>
        _refresh is { IsCompleted: false } ? _refresh : _refresh = RefreshAdaptersAsync();

    private async Task RefreshAdaptersAsync()
    {
        CopyAddressButton.IsEnabled = false;
        _reading = true;
        RefreshButton.IsEnabled = false;
        try
        {
            var (adapters, exit, tunnels) = await Task.Run(() =>
                (_inventory.EnumerateAdapters(), _inventory.ReadDefaultExit(), _inventory.EnumerateTunnels()));
            if (_closing) return;
            var current = Selected?.Id;
            _adapters = adapters;
            _exit = exit;
            ExitTitle.Text = exit.DisplayLabel;
            var count = adapters.Count(n => n.RunningIPv4 != null);
            string protection = exit.IsTunnel || tunnels.Count != 0
                ? "隧道已连接，底层网卡保持只读" : "网络配置只读";
            ExitSummary.Text = $"{count} / {adapters.Count} 个接口已连接     ·     {protection}     ·     {DateTime.Now:HH:mm:ss} 更新";
            Interfaces.ItemsSource = adapters;
            Interfaces.SelectedItem = adapters.FirstOrDefault(n => n.Id == current)
                ?? adapters.FirstOrDefault(n => n.RunningIPv4 != null) ?? adapters.FirstOrDefault();
            DrawNetwork();
        }
        catch (Exception ex)
        {
            _adapters = [];
            _exit = DefaultExit.Absent();
            Interfaces.ItemsSource = null;
            Interfaces.SelectedItem = null;
            DrawNetwork();
            ExitTitle.Text = "未刷新 · 无法读取网络";
            ExitSummary.Text = "请点击刷新重试。";
            Notify(ex.Message, true);
        }
        finally { _reading = false; RefreshButton.IsEnabled = true; }
    }

    private void InterfaceChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_ready && !_reading) DrawNetwork();
    }
    private void DrawNetwork()
    {
        var nic = Selected;
        var run = nic?.RunningIPv4;
        string medium = nic?.IsWiFi == true ? "Wi-Fi" : nic?.UsbProduct != null ? "USB 有线" : "以太网";
        AdapterLabel.Text = nic == null ? "未检测到支持 IPv4 的接口" :
            $"{medium}   ·   {(run == null ? "未连接" : "已连接")}   ·   {(nic.Config.IsDhcp ? "DHCP" : nic.Config.IsManual ? "静态地址" : "未知配置")}";
        IP.Text = run?.Address ?? "—";
        Mask.Text = run?.SubnetMask ?? "—";
        Gateway.Text = string.IsNullOrEmpty(run?.Gateway) ? "—" : run.Gateway;
        DnsLabel.Text = nic == null ? "" : nic.Description + "\nDNS    " +
            (nic.Current.DnsServers is { Count: > 0 } servers ? string.Join("   /   ",servers) : "—");
        if (nic?.PendingStaticIPv4 is {} pending)
            DnsLabel.Text += "\n待生效的静态配置    " + pending.SummaryText;
        ToolTipService.SetToolTip(IP, IP.Text);
        CopyAddressButton.IsEnabled = run != null;
        NewPreset.IsEnabled = nic != null;
        PresetList.Children.Clear();
        if (nic == null) return;
        var presets = _settings.Read(d => d.SavedIPv4Presets.Where(p => p.ServiceId == nic.Id).ToArray());
        foreach (var p in presets)
        {
            var info = new StackPanel { Spacing = 4 };
            info.Children.Add(Label(p.Name,15,true));
            info.Children.Add(Label($"{p.Address}   /   {p.Mask}   ·   {(string.IsNullOrEmpty(p.Router) ? "无网关" : p.Router)}",13));
            var copy = new Button { Content="复制" };
            copy.Click += (_,_) => Copy($"{p.Address}\t{p.Mask}\t{p.Router}");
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
        if (Selected is { RunningIPv4: { } v4 } nic) _ = CopyCurrentAsync(nic.Id, v4.Address);
    }

    private async void CreatePreset(object sender, RoutedEventArgs e)
    {
        if (Selected is {} nic) await EditPreset(nic,null);
    }

    private async Task EditPreset(AdapterService nic, IPv4Preset? existing)
    {
        if (_dialog) return;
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
                try
                {
                    if (existing is null)
                        _settings.SavePreset(nic.Id,nic.RecoveryKey,name.Text,address.Text,mask.Text,router.Text);
                    else
                        _settings.EditPreset(existing.Id,name.Text,address.Text,mask.Text,router.Text);
                }
                catch (Exception ex) { feedback.Text=ex.Message; args.Cancel=true; }
            };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary)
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
        if (_dialog) return;
        _dialog = true;
        try
        {
            var ask = new ContentDialog { XamlRoot=Root.XamlRoot, RequestedTheme=Root.RequestedTheme,
                Title="删除本地预设？", Content=p.Name, PrimaryButtonText="删除", CloseButtonText="取消" };
            if (await ask.ShowAsync() == ContentDialogResult.Primary)
            {
                _settings.DeletePreset(p.Id);
                DrawNetwork();
            }
        }
        catch (Exception ex) { Notify(ex.Message,true); }
        finally { _dialog=false; }
    }

    private void ShowQuick(object sender, RoutedEventArgs e) => OpenQuick();
    private async Task CopyCurrentAsync(string id, string address)
    {
        await ReadAdaptersAsync();
        if (_closing) return;
        if (_adapters.Any(n => n.Id == id && n.RunningIPv4?.Address == address))
            Copy(address);
        else Notify("接口地址已变化或未刷新，未复制。请重新查看。", true);
    }

    private async void OpenQuick()
    {
        if (_quick.IsOpen) { _quick.Hide(); return; }
        var layout = new StackPanel { Width=295, Spacing=12, RequestedTheme=Root.RequestedTheme };
        layout.Children.Add(Label("网络速览",19,true));
        var status = Label("正在刷新…",14,true);
        layout.Children.Add(status);
        _quick.Content = layout;
        _quick.ShowAt(QuickButton);
        await ReadAdaptersAsync();
        if (_closing || !_quick.IsOpen || _quick.Content != layout) return;
        status.Text = _adapters.Count == 0 ? "未刷新或无可用接口" : _exit.DisplayLabel;
        foreach (var nic in _adapters)
        {
            var text = nic.RunningIPv4?.Address;
            var copy = new Button { Content = text ?? "未连接", IsEnabled=text != null };
            copy.Click += async (_,_) => { _quick.Hide(); if (text!=null) await CopyCurrentAsync(nic.Id, text); };
            layout.Children.Add(Columns((Label(nic.DisplayName),1),(copy,0)));
        }
        var s=_ping.GetSnapshot();
        var go=new Button { Content=$"批量 Ping    {s.OnlineCount} / {s.TotalCount} 在线", HorizontalAlignment=HorizontalAlignment.Stretch };
        go.Click += (_,_) => { _quick.Hide(); SelectPage(1); };
        layout.Children.Add(go);
    }
}
