using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.Net.NetworkInformation;
using WinNetworkWorkbench.Core.Services;

namespace WinNetworkWorkbench.Desktop;

public sealed partial class MainWindow
{
    private volatile bool _traceDirty = true;
    private string[] _tcp = [], _udp = [];
    private string? _diagnostic;
    private bool _loadingPorts;

    private void ToggleTrace(object sender, RoutedEventArgs e)
    {
        if (_trace.IsRunning) _trace.Stop();
        else _trace.Start(TraceTarget.Text.Trim(), 5);
        PaintTrace();
    }

    private void PaintTrace()
    {
        _traceDirty = false;
        var snap = _trace.GetSnapshot();
        RunTrace.Content = snap.Running ? "停止追踪" : "开始追踪";
        ExportTrace.IsEnabled = snap.ErrorMessage is null && snap.Hops.Count > 0;
        TraceHeading.Text = snap.Running ? $"追踪中 · 第 {snap.CurrentRound} 轮" :
            snap.Hops.Count > 0 ? $"追踪结果 · {snap.TargetInput}" : "等待开始";
        TraceDetail.Text = snap.ErrorMessage ?? snap.Diagnosis?.Summary ??
            (snap.ResolvedIP is { } ip ? $"目标 {ip}" : "使用系统当前出口，采样 5 轮。");
        HopTable.Children.Clear();
        foreach (var hop in snap.Hops)
            HopTable.Children.Add(Card(Columns((Label($"第 {hop.Hop} 跳", 14, true), 0),
                (Label(hop.Hostname ?? hop.Address ?? "未响应"), 2),
                (Label(hop.AvgMs is { } ms ? $"平均 {ms:F2} ms" : "平均 —"), 1),
                (Label($"{hop.Received} / {hop.Sent}"), 0))));
    }

    private async void SaveTrace(object sender, RoutedEventArgs e)
    {
        try
        {
            var snap = _trace.GetSnapshot();
            if (snap.ErrorMessage != null || snap.Hops.Count == 0) return;
            var report = ReportExporter.BuildMtrPayload(snap, await Task.Run(() => _inventory.CaptureContext()));
            await SaveFileAsync("路径追踪", "csv", ReportExporter.ToCsv(report));
        }
        catch (Exception ex) { Notify(ex.Message, true); }
    }

    private async void LoadPorts()
    {
        if (_loadingPorts) return;
        _loadingPorts = true;
        try
        {
            var (tcp, udp) = await Task.Run(() =>
            {
                var properties = IPGlobalProperties.GetIPGlobalProperties();
                return (properties.GetActiveTcpListeners().OrderBy(p => p.Port).Select(p => $"TCP    {p}").ToArray(),
                    properties.GetActiveUdpListeners().OrderBy(p => p.Port).Select(p => $"UDP    {p}").ToArray());
            });
            if (_closing) return;
            _tcp = tcp;
            _udp = udp;
            PaintPorts();
        }
        catch (Exception ex) { Notify(ex.Message, true); }
        finally { _loadingPorts = false; }
    }

    private void SearchPorts(object sender, TextChangedEventArgs e) { if (_ready) PaintPorts(); }
    private void ChangeProtocol(object sender, SelectionChangedEventArgs e) { if (_ready) PaintPorts(); }

    private void PaintPorts()
    {
        IEnumerable<string> source = Protocol.SelectedIndex switch { 1 => _tcp, 2 => _udp, _ => _tcp.Concat(_udp) };
        var entries = source.Where(item => item.Contains(PortQuery.Text.Trim(), StringComparison.OrdinalIgnoreCase)).ToArray();
        Ports.ItemsSource = entries;
        PortSummary.Text = $"显示 {entries.Length} 项 · TCP {_tcp.Length} · UDP {_udp.Length}";
    }

    private async void Diagnose(object sender, RoutedEventArgs e)
    {
        RunCheck.IsEnabled = SaveCheck.IsEnabled = false;
        CheckProgress.Visibility = Visibility.Visible;
        CheckRows.Children.Clear();
        try
        {
            var snapshot = await Task.Run(() =>
                (_inventory.EnumerateAdapters().Count, _inventory.ReadKernelRoutes().Count,
                 _inventory.ReadDefaultExit(), _inventory.EnumerateTunnels().Count));
            var (ok, ms, error) = await IcmpProberSession.LoopbackSelfTestAsync();
            if (_closing) return;
            string[] lines =
            [
                $"IPv4 网卡   {snapshot.Item1} 张",
                $"IPv4 路由   {snapshot.Item2} 条",
                $"默认出口   {snapshot.Item3.DisplayLabel}",
                $"活动隧道   {snapshot.Item4} 个",
                ok ? $"本机回环   通过 · {ms:F3} ms" : $"本机回环   失败 · {error}"
            ];
            foreach (var line in lines) CheckRows.Children.Add(Card(Label(line)));
            _diagnostic = "网络工作台 · 本机只读诊断\r\n" + string.Join("\r\n", lines);
            SaveCheck.IsEnabled = true;
        }
        catch (Exception ex) { Notify(ex.Message, true); }
        finally
        {
            RunCheck.IsEnabled = true;
            CheckProgress.Visibility = Visibility.Collapsed;
        }
    }

    private async void SaveDiagnostic(object sender, RoutedEventArgs e)
    {
        if (_diagnostic is { } summary) await SaveFileAsync("本机诊断", "txt", summary);
    }
}
