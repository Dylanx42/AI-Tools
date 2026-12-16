using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Windows.Foundation;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;

namespace WinNetworkWorkbench.Desktop;

public sealed partial class MainWindow
{
    private volatile bool _pingDirty = true;

    private void AddTargets(object sender, RoutedEventArgs e) => AddPingText(Targets.Text);
    private void AddLoopback(object sender, RoutedEventArgs e) => AddPingText("127.0.0.1");

    private void AddPingText(string text)
    {
        var (added, duplicates, rejected) = _ping.AddTargetsFromText(text);
        if (added > 0) Targets.Text = "";
        PaintPing();
        var reason = _ping.GetSnapshot().LastRejectedInputs.FirstOrDefault()?.Reason;
        Notify($"添加 {added} 项，重复 {duplicates} 项，拒绝 {rejected} 项。" +
            (reason is null ? "" : " " + reason), rejected > 0);
    }

    private void StartPause(object sender, RoutedEventArgs e)
    {
        if (_ping.IsMonitoring) _ping.PauseOrResumeGlobal();
        else _ping.StartMonitoring();
        PaintPing();
    }

    private void StopPing(object sender, RoutedEventArgs e)
    {
        _ping.StopMonitoring();
        PaintPing();
    }

    private void ResetPing(object sender, RoutedEventArgs e) { _ping.ClearAllTargets(); PaintPing(); }
    private void MarkPing(object sender, RoutedEventArgs e) { _ping.MarkBaseline(); PaintPing(); }
    private void UnmarkPing(object sender, RoutedEventArgs e) { _ping.ClearBaseline(); PaintPing(); }
    private void FilterChanged(object sender, SelectionChangedEventArgs e) { if (_ready) PaintPing(); }
    private void ResizePlot(object sender, SizeChangedEventArgs e) { if (_ready) PaintPlot(_ping.GetSnapshot()); }

    private IEnumerable<PingHostItem> FilterTargets(PingTopSnapshot snapshot)
    {
        var filter = (PingResultFilter)Math.Max(0, Filter.SelectedIndex);
        return snapshot.Items.Where(item => PingHandoverBuilder.MatchesFilter(item, filter, snapshot.BaselineDate.HasValue));
    }

    private void PaintPing()
    {
        _pingDirty = false;
        var snapshot = _ping.GetSnapshot();
        var sent = snapshot.Items.Sum(item => (long)item.Stats.Sent);
        var received = snapshot.Items.Sum(item => (long)item.Stats.Received);
        var weightedRtt = snapshot.Items.Sum(item => (item.Stats.AvgMs ?? 0) * item.Stats.Received);
        Online.Text = $"{snapshot.OnlineCount} / {snapshot.TotalCount}";
        Sent.Text = sent.ToString();
        Loss.Text = sent == 0 ? "—" : $"{(sent - received) * 100.0 / sent:F1}%";
        Mean.Text = received == 0 ? "—" : $"{weightedRtt / received:F2}";
        RunPing.Content = !snapshot.Monitoring ? "开始监控" : snapshot.GloballyPaused ? "恢复监控" : "暂停监控";
        RunPing.IsEnabled = ClearPing.IsEnabled = ExportPing.IsEnabled = snapshot.TotalCount > 0;
        EndPing.IsEnabled = snapshot.Monitoring;
        var filtered = FilterTargets(snapshot).ToArray();
        PingStatus.Text = (snapshot.StatusMessage ?? "添加目标后开始监控。") +
            (filtered.Length > 100 ? $" 列表显示前 100 项，导出包含全部 {filtered.Length} 项。" : "");
        PingTable.Children.Clear();
        foreach (var item in filtered.Take(100))
        {
            var stats = item.Stats;
            PingTable.Children.Add(Card(Columns((Label(item.TargetInput, 14, true), 2),
                (Label(item.State.DisplayLabel()), 1),
                (Label($"{stats.Received} / {stats.Sent}"), 0),
                (Label(stats.LastMs is { } ms ? $"{ms:F2} ms" : "—"), 0))));
        }
        PaintPlot(snapshot);
    }

    private void PaintPlot(PingTopSnapshot snapshot)
    {
        Plot.Children.Clear();
        var item = snapshot.Items.FirstOrDefault(host => host.Stats.Samples.Count > 0);
        var samples = item?.Stats.Samples.TakeLast(60).ToArray() ?? [];
        PlotLabel.Text = item is null ? "延迟趋势 · 暂无采样" : $"延迟趋势 · {item.TargetInput}";
        if (samples.Length == 0 || Plot.ActualWidth <= 1) return;
        var max = Math.Max(1.0, samples.Max(sample => sample.RttMs ?? 0));
        var stroke = new SolidColorBrush(Windows.UI.Color.FromArgb(255, 36, 168, 149));
        Polyline? segment = null;
        for (int i = 0; i < samples.Length; i++)
        {
            if (samples[i].RttMs is not { } ms) { segment = null; continue; }
            if (segment is null)
            {
                segment = new Polyline { Stroke = stroke, StrokeThickness = 2 };
                Plot.Children.Add(segment);
            }
            segment.Points.Add(new Point(3 + (Plot.ActualWidth - 6) * i / Math.Max(1, samples.Length-1),
                94 - 86 * ms / max));
        }
    }

    private async void SavePing(object sender, RoutedEventArgs e)
    {
        try
        {
            var snapshot = _ping.GetSnapshot();
            var filtered = FilterTargets(snapshot).ToArray();
            if (filtered.Length == 0) { Notify("当前筛选没有可导出的目标。"); return; }
            var context = await Task.Run(() => _inventory.CaptureContext(snapshot.SelectedInterface));
            var report = ReportExporter.BuildPingTopPayload(filtered, context,
                snapshot.SelectedInterface, snapshot.ProbeIntervalSeconds, snapshot.BaselineDate);
            var format = (sender as MenuFlyoutItem)?.Tag as string ?? "csv";
            var content = format switch
            {
                "md" => ReportExporter.ToMarkdown(report),
                "json" => ReportExporter.ToJson(report),
                _ => ReportExporter.ToCsv(report)
            };
            await SaveFileAsync("批量Ping", format, content);
        }
        catch (Exception ex) { Notify(ex.Message, true); }
    }
}
