using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using System.Xml.Linq;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;
using WinNetworkWorkbench.Desktop;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class WinUiPreviewTests
{
    // 窗口代码只检查源码边界。合成参数和内存样本直接运行，不启动窗口或探测引擎。
    private static string Source(string name, [CallerFilePath] string testFile = "") =>
        File.ReadAllText(Path.Combine(Path.GetDirectoryName(testFile)!, "..", "..", "src",
            "WinNetworkWorkbench.WinUI", name));

    [Theory]
    [InlineData("0.1.0-preview.2+abc123", "0.1.0-preview.2")]
    [InlineData("4.12.0-rc.8", "4.12.0-rc.8")]
    [InlineData("4.12.0+build.7", "4.12.0")]
    [InlineData(" 4.12.0 ", "4.12.0")]
    [InlineData("+build.9", "版本未知")]
    [InlineData(null, "版本未知")]
    [InlineData("   ", "版本未知")]
    public void VersionLabelKeepsReleaseAndDropsBuildMetadata(string? raw, string expected)
    {
        Assert.Equal(expected, DisplayVersion.FromInformationalVersion(raw));
    }

    [Fact]
    public void SettingsUseBuildVersionAndManifestTracksNumericVersion()
    {
        XNamespace x = "http://schemas.microsoft.com/winfx/2006/xaml";
        var label = XDocument.Parse(Source("MainWindow.xaml")).Descendants()
            .Single(node => node.Attribute(x + "Name")?.Value == "VersionLabel");
        Assert.Null(label.Attribute("Text"));
        Ordered(Source("MainWindow.xaml.cs"), "InitializeComponent();", "VersionLabel.Text =", "{DisplayVersion.Current}");

        var version = XDocument.Parse(Source("WinNetworkWorkbench.WinUI.csproj"))
            .Descendants("Version").Single().Value;
        var identity = XDocument.Parse(Source("app.manifest")).Descendants()
            .Single(node => node.Name.LocalName == "assemblyIdentity");
        Assert.Equal(version.Split(new[] { '-', '+' }, 2)[0] + ".0", identity.Attribute("version")?.Value);
    }

    private static void Ordered(string text, params string[] fragments)
    {
        int start = 0;
        foreach (var fragment in fragments)
        {
            int found = text.IndexOf(fragment, start, StringComparison.Ordinal);
            Assert.True(found >= 0, $"缺少或顺序不符：{fragment}");
            start = found + fragment.Length;
        }
    }

    [Fact]
    public void StartupOnlyLogsFixedDebugCategoriesAndSmokeSkipsDesktopServices()
    {
        var app = Source("App.xaml.cs");
        Ordered(app, "SmokePreview.ParsePage", "if (_smokePage.HasValue) return;", "Debug.WriteLine(exception switch");
        Assert.DoesNotMatch(@"\b(File|Directory|FileStream|StreamWriter|LocalApplicationData)\b|startup-error|exception\.", app);
        Assert.DoesNotContain("$\"", app);
        Ordered(app, "if (_smokePage is int page)", "new MainWindow(page)", "Activate()", "return;", "new Mutex");
        var window = Source("MainWindow.xaml.cs");
        foreach (var call in new[] { "new SettingsStore", "new WindowsAdapterInventory", "new PingTopEngine",
                     "new MtrEngine", "new DesktopTray", "Bind(VirtualKey" })
            Ordered(window, "if (Smoke)", "ConfigureSmoke();", "return;", call);
        Ordered(window, "if (_closing || Smoke || _dialog) return;", "Clipboard.SetContent");
        Ordered(window, "if (_closing || Smoke || _dialog || !stillCurrent()) return;", "new FolderPicker");
        Assert.DoesNotContain("FileSavePicker", window);
        Assert.DoesNotContain("Debug.WriteLine(ex.", window);
        var diagnostics = Source("MainWindow.Diagnostics.cs");
        Ordered(diagnostics, "if (Smoke)", "return;", "IPGlobalProperties.GetIPGlobalProperties");
        Ordered(diagnostics, "void Diagnose(", "_inventory == null) return;", "LoopbackSelfTestAsync(token)");
    }

    [Theory]
    [InlineData("network", 0)]
    [InlineData("ping", 1)]
    [InlineData("trace", 2)]
    [InlineData("ports", 3)]
    [InlineData("diagnostics", 4)]
    public void SmokeArgumentsSelectRequestedPage(string page, int expected)
    {
        Assert.Equal<int?>(expected, SmokePreview.ParsePage(["app.exe", "--smoke-test", $"--smoke-page={page}"]));
    }

    [Fact]
    public void SmokeRequiresOptInAndDefaultsToNetwork()
    {
        Assert.Null(SmokePreview.ParsePage(["app.exe"]));
        Assert.Equal<int?>(0, SmokePreview.ParsePage(["app.exe", "--smoke-test"]));
    }

    [Fact]
    public void NarrowWindowsRespectDesktopSidebarPreference()
    {
        Ordered(Source("MainWindow.xaml.cs"), "GetDpiForWindow(handle)", "Width(1080)", "Height(760)");
        Ordered(Source("MainWindow.Navigation.cs"), "windowWidth < 820", "SetSidebarOpen(!narrow && _wideSidebar)",
            "if (_narrowWindow == true) return;", "WinUiSidebarExpanded = open");
    }

    [Fact]
    public void InvalidSmokeArgumentsNeverOpenRealDesktop()
    {
        string[][] malformed = [
            [], ["app.exe", "--smoke-page=ping"], ["app.exe", "--smoke-tesy"],
            ["app.exe", "--smoke-test", "--smoke-page="], ["app.exe", "--smoke-test", "--smoke-page=real"],
            ["app.exe", "--smoke-test", "--smoke-test"], ["app.exe", "--smoke-test", "--unrelated"],
            ["app.exe", "--smoke-test", "--smoke-page=ping", "--smoke-page=network"]
        ];
        foreach (var command in malformed)
            Assert.Equal<int?>(SmokePreview.InvalidPage, SmokePreview.ParsePage(command));
        Assert.Equal<int?>(1, SmokePreview.ParsePage(["app.exe", "--SMOKE-PAGE=PING", "--SMOKE-TEST"]));
        Ordered(Source("App.xaml.cs"), "== SmokePreview.InvalidPage", "Exit();", "return;", "new MainWindow(page)", "new Mutex");
    }

    [Fact]
    public void IndependentEndpointDoesNotInventHopNumber()
    {
        Ordered(Source("MainWindow.Diagnostics.cs"), "snap.IndependentEndpointFallback && hop.IsTarget", "跳数未知");
    }

    [Fact]
    public void SameAddressOnAnotherInterfaceDoesNotMatchCopySource()
    {
        var (adapters, _, _) = SmokePreview.Network();
        var source = Assert.Single(adapters, adapter => adapter.RunningIPv4 != null);
        var replacement = source with { InterfaceLuid = source.InterfaceLuid + 1 };
        Assert.Equal("192.0.2.12", source.RunningIPv4?.Address);
        Assert.True(source.MatchesIdentity(source));
        Assert.False(replacement.MatchesIdentity(source));
    }

    [Fact]
    public void SmokeFixtureUsesOnlyDocumentationAddressesOrLoopback()
    {
        var source = Source("SmokePreview.cs");
        var fixture = source[..source.IndexOf("internal static class NewReport", StringComparison.Ordinal)];
        Assert.DoesNotMatch(@"\b(NewReport|File|FileStream|Directory|Clipboard|SettingsStore|IcmpProberSession|Dns|HttpClient|DesktopTray)\b", fixture);
        var addresses = Regex.Matches(fixture + Source("MainWindow.Diagnostics.cs"),
            @"\b(?:\d{1,3}\.){3}(?:\d{1,3}|\{i\})");
        Assert.NotEmpty(addresses);
        foreach (Match address in addresses)
            Assert.Matches(@"^(?:127\.0\.0\.1|255\.255\.255\.0|(?:192\.0\.2|198\.51\.100|203\.0\.113)\.(?:\d+|\{i\}))$", address.Value);
    }

    [Fact]
    public void ClosingAndChangingTargetsBlockLateResults()
    {
        var window = Source("MainWindow.xaml.cs");
        Ordered(window, "void Shutdown()", "_closing = true", "_pulse.Stop()", "_ping?.Dispose()",
            "_trace?.Dispose()", "_lifetime.Cancel()");
        Ordered(window, "_dialog = true;", "await build(token)", "if (_closing || !stillCurrent()) return;",
            "PickSingleFolderAsync", "if (_closing || folder is null || !stillCurrent()) return;",
            "dialog.ShowAsync()", "_closing || !stillCurrent()) return;", "NewReport.Destination",
            "NewReport.WriteAsync", "() => !_closing && stillCurrent()", "finally");
        var diagnostics = Source("MainWindow.Diagnostics.cs");
        Ordered(diagnostics, "bool CanExportTrace", "!snap.Running", "MatchesTraceTarget(snap)",
            "void SaveTrace", "!CanExportTrace(snap)", "CaptureContext()", "() => CanExportTrace(snap)");
        Ordered(diagnostics, "_diagnostic = null;", "if (_closing) return;", "LoopbackSelfTestAsync(token)",
            "if (_closing) return;", "SaveCheck.IsEnabled = true");
        var network = Source("MainWindow.Network.cs");
        Ordered(network, "Task CopyCurrentAsync", "await ReadAdaptersAsync()", "MatchesIdentity(source)",
            "RunningIPv4?.Address == address", "Copy(address)");
    }

    [Fact]
    public void StopClickCanNeverStartANewTraceOrStopTheNextRun()
    {
        var diagnostics = Source("MainWindow.Diagnostics.cs");
        Ordered(Source("MainWindow.xaml"), "Click=\"StartTrace\"", "x:Name=\"TraceStopSlot\"");
        Ordered(diagnostics, "void StartTrace(", "_displayedTrace is not { Running: false }", "_trace.IsRunning",
            "_trace.Start(", "void StopTrace(", "UiBoundary.CanStopTrace(sender, TraceStopSlot.Content, _displayedTrace, _trace.IsRunning)",
            "_trace.Stop()", "PaintTrace();",
            "snap.Running && TraceStopSlot.Content is null", "new Button", "stop.Click += StopTrace",
            "TraceStopSlot.Content = stop", "previous.Click -= StopTrace", "TraceStopSlot.Content = null");
        Assert.Single(Regex.Matches(diagnostics, @"_trace\.Start\(").Cast<Match>());
    }

    [Fact]
    public void PingActionsCheckBothInputPathsAndSeparateStopFromReset()
    {
        var ping = Source("MainWindow.Ping.cs");
        Ordered(ping, "AddPingText(false)", "AddPingText(true)", "UiBoundary.PrepareTargets(loopback ?",
            "snapshot.Monitoring", "if (hosts is null)", "if (_ping.IsMonitoring)", "_ping.AddTargetsFromText(hosts)");
        Assert.Single(Regex.Matches(ping, @"\.AddTargetsFromText\(").Cast<Match>());
        Ordered(ping, "void StartPause(", "UiBoundary.DecidePingAction(_displayedPing, engine.GetSnapshot())",
            "action == PingRunAction.Start", "engine.StartMonitoring()", "action == PingRunAction.TogglePause",
            "engine.PauseOrResumeGlobal()", "void StopPing(", "engine.StopPreservingResults()",
            "void ResetPing(", "engine.ClearAllTargets()",
            "Targets.IsEnabled = AddButton.IsEnabled = LoopbackButton.IsEnabled = !Smoke && !snapshot.Monitoring",
            "UiBoundary.HasPingResults(filtered)", "void SavePing(", "if (!UiBoundary.HasPingResults(filtered))");
        Assert.DoesNotContain("StopMonitoring(", ping);
    }

    [Fact]
    public void QuickPingDoesNotReportZeroOnlineWhenSuccessfulTargetIsPaused()
    {
        var sample = SmokePreview.Ping();
        var online = sample.Items.First(PingHandoverBuilder.IsOnline);
        Assert.True(online.Stats.Received > 0);
        var paused = sample with
        {
            Monitoring = true, GloballyPaused = true,
            Items = [online with { State = HostMonitorState.Paused }],
            TotalCount = 1, PausedCount = 1, OnlineCount = 0, AbnormalCount = 0
        };

        var text = UiBoundary.QuickPingText(paused);
        Assert.Contains("已暂停", text);
        Assert.Contains("1 个目标", text);
        Assert.DoesNotContain("在线", text);
        Assert.DoesNotContain("已停止", text);
    }

    [Fact]
    public void QuickPingDistinguishesStoppedSamplesFromLiveAndPendingTargets()
    {
        var stopped = SmokePreview.Ping();
        Assert.True(stopped.OnlineCount > 0);
        var counts = $"{stopped.OnlineCount} / {stopped.TotalCount}";
        var history = UiBoundary.QuickPingText(stopped);
        Assert.Contains("已停止", history);
        Assert.Contains($"历史在线 {counts}", history);
        Assert.Contains($"{counts} 在线", UiBoundary.QuickPingText(stopped with { Monitoring = true }));

        var pending = stopped.Items[0] with { Stats = RollingPingStats.Empty, State = HostMonitorState.Pending };
        var draft = stopped with { Items = [pending], TotalCount = 1, OnlineCount = 0, PendingCount = 1, AbnormalCount = 0 };
        Assert.Contains("暂无结果", UiBoundary.QuickPingText(draft));
        Assert.DoesNotContain("在线", UiBoundary.QuickPingText(draft));
        var lost = stopped.Items.First(item => item.Stats.Sent > 0 && item.Stats.Received == 0);
        var offline = draft with { Items = [lost], PendingCount = 0, AbnormalCount = 1 };
        Assert.Contains("历史在线 0 / 1", UiBoundary.QuickPingText(offline));
        Assert.DoesNotContain("已停止", UiBoundary.QuickPingText(draft with { Items = [], TotalCount = 0, PendingCount = 0 }));
        Ordered(Source("MainWindow.Network.cs"), "void UpdateQuickPing(", "_quickPing.Content = UiBoundary.QuickPingText(snapshot)");
    }

    [Theory]
    [InlineData("", "host.example")]
    [InlineData("bad!", "other!")]
    [InlineData("host.example", "other.example")]
    public void EditingFailedTraceTargetHidesOldErrorEvenWithoutHops(string submitted, string edited)
    {
        var failed = SmokePreview.Trace() with { TargetInput = "", ResolvedIP = null, Hops = [], ErrorMessage = "示例错误" };
        Assert.True(UiBoundary.MatchesTraceTarget(failed, submitted, submitted));
        Assert.False(UiBoundary.MatchesTraceTarget(failed, edited, submitted));
        Assert.False(UiBoundary.MatchesTraceTarget(SmokePreview.Trace(), edited, edited));

        var diagnostics = Source("MainWindow.Diagnostics.cs");
        Ordered(diagnostics, "_submittedTraceTarget = TraceTarget.Text.Trim()", "_trace.Start(_submittedTraceTarget, 5)",
            "void TraceTargetChanged(", "PaintTrace()", "UiBoundary.MatchesTraceTarget(snap, TraceTarget.Text, _submittedTraceTarget)",
            "HopTable.Children.Clear()", "!snap.Running && (snap.Hops.Count > 0 || snap.ErrorMessage != null) && !MatchesTraceTarget(snap)",
            "目标已更改", "return;", "TraceDetail.Text = snap.ErrorMessage");
    }

    [Fact]
    public void TaskbarRecoveryRefreshesTrayControlsWithoutShowingTheWindowOnSuccess()
    {
        var tray = Source("DesktopTray.cs");
        var recovery = tray[tray.IndexOf("msg == _taskbarCreated", StringComparison.Ordinal)..
            tray.IndexOf("return DefSubclassProc", StringComparison.Ordinal)];
        Ordered(recovery, "wasInstalled = Installed", "Installed = Shell_NotifyIconW",
            "if (Installed != wasInstalled) InstalledChanged?.Invoke()", "if (!Installed) _show(false)");
        Assert.Single(Regex.Matches(recovery, @"_show\(").Cast<Match>());

        var window = Source("MainWindow.xaml.cs");
        var start = window.IndexOf("_tray.InstalledChanged +=", StringComparison.Ordinal);
        var callback = window[start..window.IndexOf("});", start, StringComparison.Ordinal)];
        Ordered(callback, "_queue.TryEnqueue", "if (!_closing) UpdateTrayState();");
        Assert.DoesNotMatch(@"AppWindow\.Show|Activate\(|OpenQuick\(", callback);
        Ordered(window, "void UpdateTrayState()", "TrayHide.IsEnabled = _tray.Installed", "TrayTip.Text = (_tray.Installed");
    }

    [Fact]
    public void OverviewAndQuickViewDistinguishLinkFromAddress()
    {
        var network = Source("MainWindow.Network.cs");
        Ordered(network, "adapters.Count(UiBoundary.LinkUp)", "个接口已连接", "UiBoundary.NetworkState(nic)",
            "void OpenQuick()", "UiBoundary.NetworkState(nic)", "Content = text ?? state");
        Assert.DoesNotContain("\"未连接\"", network);
    }

    [Fact]
    public void RefreshAndAmbiguousPresetIdsBlockDeletion()
    {
        var network = Source("MainWindow.Network.cs");
        Ordered(network, "Task RemovePreset(", "_dialog || _reading", "ask.ShowAsync()", "&& !_closing",
            "matches.Length != 1 || matches[0] != p", "return;", "_settings.DeletePreset(p.Id)");
        Ordered(network, "Task RefreshAdaptersAsync()", "_reading = true;", "finally", "_reading = false;",
            "if (!_closing)", "UpdateRefresh()");
    }

    [Fact]
    public void EmptyAndPartialImportsCannotClearUnrelatedDrafts()
    {
        var ping = Source("MainWindow.Ping.cs");
        Ordered(ping, "added > 0 && Targets.Text == draft", "Targets.Text = PingPreview.DraftAfterImport");
        const string draft = "192.0.2.10\n无效输入!";
        Assert.Equal(draft, PingPreview.DraftAfterImport(draft, false, 1));
        Assert.Equal(draft, PingPreview.DraftAfterImport(draft, true, 0));
    }

    [Fact]
    public void FilteredExportIncludesOtherPagesButExcludesUnresponsiveTarget()
    {
        XNamespace x = "http://schemas.microsoft.com/winfx/2006/xaml";
        var controls = XDocument.Parse(Source("MainWindow.xaml")).Descendants()
            .Where(node => node.Attribute(x + "Name") != null).ToDictionary(node => node.Attribute(x + "Name")!.Value);
        Assert.Equal("TraceTargetChanged", (string?)controls["TraceTarget"].Attribute("TextChanged"));
        var labels = controls["Filter"].Elements().Select(node => node.Value).ToArray();
        Assert.Equal(new[] { "全部目标", "在线", "零丢包", "待复核", "异常" }, labels);
        var all = Enumerable.Range(1, PingPreview.PageSize + 2).Select(i =>
        {
            string target = $"192.0.2.{i}";
            var stats = new RollingStatsAccumulator();
            stats.Record(i == 2 ? null : 5d, DateTimeOffset.UnixEpoch);
            return new PingHostItem(target, i, target, target, null, null, false, false,
                i == 2 ? HostMonitorState.Unreachable : HostMonitorState.Alive, stats.Snapshot(),
                null, null, null, null, null, null, null, null, null);
        }).ToArray();
        var filter = (PingResultFilter)Array.IndexOf(labels, "在线");
        var filtered = all.Where(item => PingHandoverBuilder.MatchesFilter(item, filter, false)).ToArray();
        var last = PingPreview.GetPage(filtered, int.MaxValue);
        Assert.Equal(1, last.Page);
        Assert.Equal(all[^1], Assert.Single(last.Rows));
        var context = new LocalNetworkContext(DateTimeOffset.UnixEpoch, DefaultExit.Absent(), [], [], null);
        var report = ReportExporter.BuildPingTopPayload(filtered, context, null, 1, null);
        Assert.Equal(all.Length - 1, report.Rows.Count);
        Assert.DoesNotContain(report.Rows, row => row.Cells["目标"] == all[1].TargetInput);
        Assert.Equal(all[^1].TargetInput, report.Rows[^1].Cells["目标"]);
        var empty = filtered.Where(item => PingHandoverBuilder.MatchesFilter(item, PingResultFilter.Clean, true));
        Assert.Empty(PingPreview.GetPage(empty.ToArray(), last.Page).Rows);
        Ordered(Source("MainWindow.Ping.cs"), "PingPreview.GetPage(filtered,", "_plotHost = rows.",
            "void SavePing", "var filtered = _filtered;", "BuildPingTopPayload(filtered,");
    }
}
