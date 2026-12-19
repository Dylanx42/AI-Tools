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

    private void AddTargets(object sender, RoutedEventArgs e) => AddPingText(false);
    private void AddLoopback(object sender, RoutedEventArgs e) => AddPingText(true);

    private void AddPingText(bool loopback)
    {
        var draft = Targets.Text;
        var (added, duplicates, rejected) = _ping.AddTargetsFromText(loopback ? "127.0.0.1" : draft);
        Targets.Text = PingPreview.DraftAfterImport(draft, loopback, rejected);
        PaintPing();
        var reason = string.Join("；", _ping.GetSnapshot().LastRejectedInputs.Take(3)
            .Select(r => $"{r.Input}：{r.Reason}"));
        Notify($"添加 {added} 项，重复 {duplicates} 项，拒绝 {rejected} 项。" +
            (rejected == 0 ? "" : " 已保留输入。" + reason), rejected > 0);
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
    private void FilterChanged(object sender, SelectionChangedEventArgs e) { if (_ready) { _pingPage = 0; PaintPing(); } }
    private void ResizePlot(object sender, SizeChangedEventArgs e) { if (_ready) PaintPlot(_ping.GetSnapshot()); }

    private IEnumerable<PingHostItem> FilterTargets(PingTopSnapshot snapshot)
    {
        var filter = (PingResultFilter)Math.Max(0, Filter.SelectedIndex);
        return snapshot.Items.Where(item => PingHandoverBuilder.MatchesFilter(item, filter, snapshot.BaselineDate.HasValue));
    }

    private int _pingPage;
    private readonly List<TextBlock[]> _pingRows = [];

    private void ChangePingPage(object sender, RoutedEventArgs e)
    {
        _pingPage += sender is Button button && button == NextPing ? 1 : -1;
        PaintPing();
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
        ExportPing.IsEnabled = filtered.Length > 0;
        PingStatus.Text = snapshot.StatusMessage ?? "添加目标后开始监控。";
        var (page, pages, rows) = PingPreview.GetPage(filtered, _pingPage);
        _pingPage = page;
        PingPageInfo.Text = $"{page + 1} / {pages} 页 · 共 {filtered.Length} 项";
        PrevPing.IsEnabled = page > 0;
        NextPing.IsEnabled = page + 1 < pages;
        while (_pingRows.Count < rows.Length)
        {
            TextBlock[] cells = [Label("", 14, true), Label(""), Label(""), Label("")];
            _pingRows.Add(cells);
            PingTable.Children.Add(Card(Columns((cells[0], 2), (cells[1], 1), (cells[2], 0), (cells[3], 0))));
        }
        for (int i = 0; i < _pingRows.Count; i++)
        {
            PingTable.Children[i].Visibility = i < rows.Length ? Visibility.Visible : Visibility.Collapsed;
            if (i >= rows.Length) continue;
            var cells = _pingRows[i];
            var item = rows[i];
            var stats = item.Stats;
            cells[0].Text = item.TargetInput;
            cells[1].Text = item.State.DisplayLabel();
            cells[2].Text = $"{stats.Received} / {stats.Sent}";
            cells[3].Text = stats.LastMs is { } ms ? $"{ms:F2} ms" : "—";
        }
        PaintPlot(snapshot);
    }

    private void PaintPlot(PingTopSnapshot snapshot)
    {
        Plot.Children.Clear();
        var item = PingPreview.GetPage(FilterTargets(snapshot).ToArray(), _pingPage).Rows.FirstOrDefault(host => host.Stats.Samples.Count > 0);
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
