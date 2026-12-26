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
    private PingTopSnapshot? _displayedPing;
    private PingHostItem[] _filtered = [];
    private PingHostItem? _plotHost;

    private void AddTargets(object sender, RoutedEventArgs e) => AddPingText(false);
    private void AddLoopback(object sender, RoutedEventArgs e) => AddPingText(true);

    private void AddPingText(bool loopback)
    {
        if (!_ready || _dialog || _page != 1 || _ping == null) return;
        var draft = Targets.Text;
        try
        {
            var snapshot = _ping.GetSnapshot();
            var (hosts, error) = UiBoundary.PrepareTargets(loopback ? "127.0.0.1" : draft,
                snapshot.Monitoring, snapshot.Items.Select(item => item.TargetInput));
            if (hosts is null) { Notify(error!, true); return; }
            // 目标列表仅由界面线程修改，预检和添加之间不让出调度权。
            if (_ping.IsMonitoring) { Notify("请先停止监控，再添加目标。", true); return; }
            var (added, duplicates, rejected) = _ping.AddTargetsFromText(hosts);
            if (!loopback && added > 0 && Targets.Text == draft)
                Targets.Text = PingPreview.DraftAfterImport(draft, loopback, rejected);
            PaintPing();
            var reason = string.Join("；", _displayedPing!.LastRejectedInputs.Take(3)
                .Select(r => $"{r.Input}：{r.Reason}"));
            Notify($"添加 {added} 项，重复 {duplicates} 项，拒绝 {rejected} 项。" +
                (rejected == 0 ? "" : " 已保留输入。" + reason), rejected > 0);
        }
        catch (Exception ex) { Notify(ex.Message, true); }
    }

    private void ChangePing(Action<PingTopEngine> action)
    {
        if (!_ready || _dialog || _ping == null) return;
        try { action(_ping); }
        catch (Exception ex) { Notify(ex.Message, true); }
        finally { if (!_closing) PaintPing(); }
    }

    private void StartPause(object sender, RoutedEventArgs e) => ChangePing(engine =>
    {
        var action = UiBoundary.DecidePingAction(_displayedPing, engine.GetSnapshot());
        if (action == PingRunAction.Start) engine.StartMonitoring();
        else if (action == PingRunAction.TogglePause) engine.PauseOrResumeGlobal();
    });

    private void StopPing(object sender, RoutedEventArgs e) => ChangePing(engine => engine.StopPreservingResults());
    private void ResetPing(object sender, RoutedEventArgs e) => ChangePing(engine => engine.ClearAllTargets());
    private void MarkPing(object sender, RoutedEventArgs e) => ChangePing(engine => engine.MarkBaseline());
    private void UnmarkPing(object sender, RoutedEventArgs e) => ChangePing(engine => engine.ClearBaseline());
    private void FilterChanged(object sender, SelectionChangedEventArgs e) { if (_ready) { _pingPage = 0; PaintPing(); } }
    private void ResizePlot(object sender, SizeChangedEventArgs e) { if (_ready && _page == 1) PaintPlot(); }

    private IEnumerable<PingHostItem> FilterTargets(PingTopSnapshot snapshot)
    {
        var filter = (PingResultFilter)Math.Max(0, Filter.SelectedIndex);
        return snapshot.Items.Where(item => PingHandoverBuilder.MatchesFilter(item, filter, snapshot.BaselineDate.HasValue));
    }

    private int _pingPage;
    private readonly List<TextBlock[]> _pingRows = [];

    private void ChangePingPage(object sender, RoutedEventArgs e)
    {
        if (!_ready || _dialog || sender is not Button { IsEnabled: true } button) return;
        _pingPage += button == NextPing ? 1 : -1;
        PaintPing();
    }

    private void PaintPing()
    {
        _pingDirty = false;
        var snapshot = _ping?.GetSnapshot() ?? _displayedPing ?? SmokePreview.Ping();
        _displayedPing = snapshot;
        var filtered = _filtered = FilterTargets(snapshot).ToArray();
        var sent = filtered.Sum(item => (long)item.Stats.Sent);
        var received = filtered.Sum(item => (long)item.Stats.Received);
        var weightedRtt = filtered.Sum(item => (item.Stats.AvgMs ?? 0) * item.Stats.Received);
        Online.Text = snapshot.GloballyPaused ? "已暂停"
            : $"{filtered.Count(PingHandoverBuilder.IsOnline)} / {filtered.Length}";
        Sent.Text = sent.ToString();
        Loss.Text = sent == 0 ? "—" : $"{(sent - received) * 100.0 / sent:F1}%";
        Mean.Text = received == 0 ? "—" : $"{weightedRtt / received:F2}";
        RunPing.Content = !snapshot.Monitoring ? "开始监控" : snapshot.GloballyPaused ? "恢复监控" : "暂停监控";
        RunPing.IsEnabled = ClearPing.IsEnabled = MorePing.IsEnabled = !Smoke && snapshot.TotalCount > 0;
        Targets.IsEnabled = AddButton.IsEnabled = LoopbackButton.IsEnabled = !Smoke && !snapshot.Monitoring;
        EndPing.IsEnabled = !Smoke && snapshot.Monitoring;
        ExportPing.IsEnabled = ExportMarkdown.IsEnabled = ExportJson.IsEnabled = !Smoke && UiBoundary.HasPingResults(filtered);
        var scope = snapshot.BaselineDate.HasValue ? "零丢包与待复核按核对起点计算。" : "";
        PingStatus.Text = (snapshot.StatusMessage ?? "添加目标后开始监控。") + scope +
            (Smoke ? " 统计包含筛选后的所有页。" : " 统计和导出包含筛选后的所有页。");
        var (page, pages, rows) = PingPreview.GetPage(filtered, _pingPage);
        _pingPage = page;
        PingPageInfo.Text = filtered.Length == 0 ? "没有符合条件的目标" :
            $"{page + 1} / {pages} 页 · {filtered.Length} 项（共 {snapshot.TotalCount} 项）";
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
        _plotHost = rows.FirstOrDefault(host => host.Stats.Samples.TakeLast(60).Any(s => s.RttMs.HasValue))
            ?? rows.FirstOrDefault(host => host.Stats.Samples.Count > 0);
        PaintPlot();
    }

    private void PaintPlot()
    {
        Plot.Children.Clear();
        var item = _plotHost;
        var samples = item?.Stats.Samples.TakeLast(60).ToArray() ?? [];
        PlotLabel.Text = item is null ? "延迟趋势 · 本页暂无采样" :
            $"延迟趋势 · {item.TargetInput} · 最近 {samples.Length} 次" +
            (samples.All(s => s.RttMs == null) ? "均无响应" : "（毫秒）");
        if (samples.Length == 0 || Plot.ActualWidth <= 6) return;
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
            var point = new Point(3 + (Plot.ActualWidth - 6) * i / Math.Max(1, samples.Length-1),
                94 - 86 * ms / max);
            segment.Points.Add(point);
            if (segment.Points.Count == 1 && (i + 1 == samples.Length || samples[i + 1].RttMs == null))
            {
                var dot = new Ellipse { Fill = stroke, Width = 5, Height = 5 };
                Canvas.SetLeft(dot, point.X - 2.5);
                Canvas.SetTop(dot, point.Y - 2.5);
                Plot.Children.Add(dot);
            }
        }
    }

    private async void SavePing(object sender, RoutedEventArgs e)
    {
        if (!_ready || _dialog || _page != 1 || _inventory == null || _displayedPing is not { } snapshot) return;
        var filtered = _filtered;
        if (!UiBoundary.HasPingResults(filtered)) { Notify("当前筛选暂无可导出的采样或错误记录。"); return; }
        var format = (sender as MenuFlyoutItem)?.Tag as string ?? "csv";
        await SaveFileAsync("批量 Ping", format, token => Task.Run(() =>
        {
            var context = _inventory.CaptureContext(snapshot.SelectedInterface);
            token.ThrowIfCancellationRequested();
            var report = ReportExporter.BuildPingTopPayload(filtered, context,
                snapshot.SelectedInterface, snapshot.ProbeIntervalSeconds, snapshot.BaselineDate);
            return format switch
            {
                "md" => ReportExporter.ToMarkdown(report),
                "json" => ReportExporter.ToJson(report),
                _ => ReportExporter.ToCsv(report)
            };
        }, token), () => _page == 1 && ReferenceEquals(filtered, _filtered));
    }
}
