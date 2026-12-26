using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.Net.NetworkInformation;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;

namespace WinNetworkWorkbench.Desktop;

public sealed partial class MainWindow
{
    private volatile bool _traceDirty = true;
    private string[] _tcp = [], _udp = [];
    private string? _diagnostic;
    private bool _loadingPorts, _portsFailed, _checking;
    private MtrStateSnapshot? _displayedTrace;
    private string _submittedTraceTarget = "";

    private void StartTrace(object sender, RoutedEventArgs e)
    {
        if (!_ready || _dialog || _page != 2 || _trace == null ||
            _displayedTrace is not { Running: false } || _trace.IsRunning) return;
        _submittedTraceTarget = TraceTarget.Text.Trim();
        try { _trace.Start(_submittedTraceTarget, 5); }
        catch (Exception ex) { Notify(ex.Message, true); }
        finally { if (!_closing) PaintTrace(); }
    }

    private void StopTrace(object sender, RoutedEventArgs e)
    {
        if (!_ready || _dialog || _page != 2 || _trace == null) return;
        try
        {
            if (UiBoundary.CanStopTrace(sender, TraceStopSlot.Content, _displayedTrace, _trace.IsRunning))
                _trace.Stop();
        }
        catch (Exception ex) { Notify(ex.Message, true); }
        finally { if (!_closing) PaintTrace(); }
    }

    private void TraceTargetChanged(object sender, TextChangedEventArgs e)
    {
        if (_ready && _page == 2) PaintTrace();
    }

    private bool MatchesTraceTarget(MtrStateSnapshot snap) =>
        UiBoundary.MatchesTraceTarget(snap, TraceTarget.Text, _submittedTraceTarget);

    private bool CanExportTrace(MtrStateSnapshot snap) =>
        !Smoke && _page == 2 && ReferenceEquals(snap, _displayedTrace) && !snap.Running &&
        snap.ErrorMessage is null && snap.Hops.Count > 0 && MatchesTraceTarget(snap);

    private void PaintTrace()
    {
        _traceDirty = false;
        var snap = _displayedTrace = _trace?.GetSnapshot() ?? SmokePreview.Trace();
        // 每次追踪独享一个停止按钮。刷新中保留实例，结束后让迟到的点击失效。
        if (snap.Running && TraceStopSlot.Content is null)
        {
            var stop = new Button { Content = "停止追踪", Style = RunTrace.Style, IsEnabled = !Smoke };
            stop.Click += StopTrace;
            TraceStopSlot.Content = stop;
        }
        else if (!snap.Running && TraceStopSlot.Content is Button previous)
        {
            previous.Click -= StopTrace;
            TraceStopSlot.Content = null;
        }
        RunTrace.Visibility = snap.Running ? Visibility.Collapsed : Visibility.Visible;
        TraceStopSlot.Visibility = snap.Running ? Visibility.Visible : Visibility.Collapsed;
        TraceTarget.IsEnabled = !Smoke && !snap.Running;
        ExportTrace.IsEnabled = CanExportTrace(snap);
        HopTable.Children.Clear();
        if (!snap.Running && (snap.Hops.Count > 0 || snap.ErrorMessage != null) && !MatchesTraceTarget(snap))
        {
            TraceHeading.Text = "目标已更改";
            TraceDetail.Text = "请重新追踪以查看和导出新目标的结果。";
            return;
        }
        TraceHeading.Text = snap.Running ? $"追踪中 · 第 {snap.CurrentRound} 轮" :
            snap.Hops.Count > 0 ? $"追踪结果 · {snap.TargetInput}" : "等待开始";
        TraceDetail.Text = snap.ErrorMessage ?? snap.Diagnosis?.Summary ??
            (snap.ResolvedIP is { } ip ? $"目标 {ip}" : "使用系统当前出口，采样 5 轮。");
        foreach (var hop in snap.Hops)
            HopTable.Children.Add(Card(Columns((Label(
                snap.IndependentEndpointFallback && hop.IsTarget ? "终点补采 · 跳数未知" : $"第 {hop.Hop} 跳", 14, true), 0),
                (Label(hop.Hostname ?? hop.Address ?? "未响应"), 2),
                (Label(hop.AvgMs is { } ms ? $"平均 {ms:F2} ms" : "平均 —"), 1),
                (Label($"{hop.Received} / {hop.Sent}"), 0))));
    }

    private async void SaveTrace(object sender, RoutedEventArgs e)
    {
        if (!_ready || _dialog || _inventory == null || _displayedTrace is not { } snap || !CanExportTrace(snap)) return;
        await SaveFileAsync("路径追踪", "csv", token => Task.Run(() =>
        {
            var context = _inventory.CaptureContext();
            token.ThrowIfCancellationRequested();
            return ReportExporter.ToCsv(ReportExporter.BuildMtrPayload(snap, context));
        }, token), () => CanExportTrace(snap));
    }

    private async void LoadPorts()
    {
        if (!_ready || _dialog || _loadingPorts) return;
        _loadingPorts = true;
        try
        {
            UpdateRefresh();
            if (Smoke)
            {
                _tcp = ["TCP    127.0.0.1:8080", "TCP    192.0.2.12:8443"];
                _udp = ["UDP    127.0.0.1:5353"];
                _portsFailed = false;
                PaintPorts();
                return;
            }
            var token = _lifetime.Token;
            var (tcp, udp) = await Task.Run(() =>
            {
                var properties = IPGlobalProperties.GetIPGlobalProperties();
                var listeners = properties.GetActiveTcpListeners().OrderBy(p => p.Port).Select(p => $"TCP    {p}").ToArray();
                token.ThrowIfCancellationRequested();
                return (listeners, properties.GetActiveUdpListeners().OrderBy(p => p.Port).Select(p => $"UDP    {p}").ToArray());
            }, token);
            if (_closing) return;
            _tcp = tcp;
            _udp = udp;
            _portsFailed = false;
            PaintPorts();
        }
        catch (Exception ex)
        {
            if (_closing) return;
            _tcp = _udp = [];
            _portsFailed = true;
            PaintPorts();
            if (_page == 3) Notify(ex.Message, true);
        }
        finally { _loadingPorts = false; UpdateRefresh(); }
    }

    private void SearchPorts(object sender, TextChangedEventArgs e) { if (_ready) PaintPorts(); }
    private void ChangeProtocol(object sender, SelectionChangedEventArgs e) { if (_ready) PaintPorts(); }
    private void PortRowLoaded(object sender, RoutedEventArgs e)
    {
        if (!_closing && sender is TextBlock row) row.IsTextSelectionEnabled = !Smoke;
    }

    private void PaintPorts()
    {
        if (_portsFailed)
        {
            Ports.ItemsSource = null;
            PortSummary.Text = "读取失败，请刷新重试。";
            return;
        }
        var query = PortQuery.Text.Trim();
        IEnumerable<string> source = Protocol.SelectedIndex switch { 1 => _tcp, 2 => _udp, _ => _tcp.Concat(_udp) };
        var entries = source.Where(item => item.Contains(query, StringComparison.OrdinalIgnoreCase)).ToArray();
        Ports.ItemsSource = entries;
        PortSummary.Text = $"显示 {entries.Length} 项 · TCP {_tcp.Length} · UDP {_udp.Length}";
    }

    private void ShowChecks(string[] lines)
    {
        CheckRows.Children.Clear();
        foreach (var line in lines) CheckRows.Children.Add(Card(Label(line)));
    }

    private async void Diagnose(object sender, RoutedEventArgs e)
    {
        if (!_ready || _page != 4 || _checking || _dialog || _inventory == null) return;
        _checking = true;
        _diagnostic = null;
        try
        {
            UpdateRefresh();
            RunCheck.IsEnabled = SaveCheck.IsEnabled = false;
            CheckProgress.Visibility = Visibility.Visible;
            CheckRows.Children.Clear();
            var token = _lifetime.Token;
            var snapshot = await Task.Run(() =>
            {
                var (adapters, exit, tunnels) = ReadNetwork(token);
                token.ThrowIfCancellationRequested();
                return (Adapters: adapters.Count, Routes: _inventory.ReadKernelRoutes().Count, Exit: exit, Tunnels: tunnels);
            }, token);
            if (_closing) return;
            var (ok, ms, error) = await IcmpProberSession.LoopbackSelfTestAsync(token);
            if (_closing) return;
            string[] lines =
            [
                $"IPv4 网卡   {snapshot.Adapters} 张",
                $"IPv4 路由   {snapshot.Routes} 条",
                $"默认出口   {snapshot.Exit.DisplayLabel}",
                $"活动隧道   {snapshot.Tunnels} 个",
                ok ? $"本机回环   通过 · {ms:F3} ms" : $"本机回环   失败 · {error}"
            ];
            ShowChecks(lines);
            _diagnostic = "网络工作台 · 本机只读诊断\r\n" + string.Join("\r\n", lines);
            SaveCheck.IsEnabled = true;
        }
        catch (Exception ex)
        {
            if (!_closing) ShowChecks(["自检未完成，请重试。", ex.Message]);
        }
        finally
        {
            _checking = false;
            if (!_closing)
            {
                RunCheck.IsEnabled = true;
                CheckProgress.Visibility = Visibility.Collapsed;
                UpdateRefresh();
            }
        }
    }

    private async void SaveDiagnostic(object sender, RoutedEventArgs e)
    {
        if (_ready && !_checking && _diagnostic is { } summary)
            await SaveFileAsync("本机诊断", "txt", _ => Task.FromResult(summary),
                () => _page == 4 && !_checking && ReferenceEquals(summary, _diagnostic));
    }
}
