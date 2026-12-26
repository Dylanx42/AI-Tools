using System.Text;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;
using WinNetworkWorkbench.Core.Validation;
using WinNetworkWorkbench.Desktop;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class UiBoundaryTests
{
    [Fact]
    public void StalePauseOrResumeAfterFailureRequiresAnotherClickToStart()
    {
        var stopped = SmokePreview.Ping() with { StatusMessage = "监控失败：示例异常" };
        var running = stopped with { Monitoring = true, StatusMessage = "正在监控…" };
        var paused = running with { GloballyPaused = true, StatusMessage = "已全局暂停采样。" };

        Assert.Equal(PingRunAction.RefreshOnly, UiBoundary.DecidePingAction(running, stopped));
        Assert.Equal(PingRunAction.RefreshOnly, UiBoundary.DecidePingAction(paused, stopped));
        Assert.Equal(PingRunAction.RefreshOnly, UiBoundary.DecidePingAction(null, stopped));
        Assert.Equal(PingRunAction.Start, UiBoundary.DecidePingAction(stopped, stopped));
    }

    [Fact]
    public void PingToggleRequiresMatchingRunStateButAllowsNewSamples()
    {
        var stopped = SmokePreview.Ping();
        var running = stopped with { Monitoring = true };
        var paused = running with { GloballyPaused = true };

        Assert.Equal(PingRunAction.RefreshOnly, UiBoundary.DecidePingAction(stopped, running));
        Assert.Equal(PingRunAction.RefreshOnly, UiBoundary.DecidePingAction(stopped, paused));
        Assert.Equal(PingRunAction.RefreshOnly, UiBoundary.DecidePingAction(running, paused));
        Assert.Equal(PingRunAction.RefreshOnly, UiBoundary.DecidePingAction(paused, running));
        Assert.Equal(PingRunAction.TogglePause, UiBoundary.DecidePingAction(running, running with { OnlineCount = 0 }));
        Assert.Equal(PingRunAction.TogglePause, UiBoundary.DecidePingAction(paused, paused));
    }

    [Fact]
    public void CompletedTraceAndIdenticalTargetInNextRunRejectOldStop()
    {
        var first = new object();
        var next = new object();
        var finished = SmokePreview.Trace();
        var displayed = finished with { Running = true };
        Assert.True(UiBoundary.CanStopTrace(first, first, displayed, true));
        Assert.False(UiBoundary.CanStopTrace(first, first, displayed, false));
        Assert.False(UiBoundary.CanStopTrace(first, null, finished, false));
        Assert.False(UiBoundary.CanStopTrace(first, next, displayed, true));
        Assert.False(UiBoundary.CanStopTrace(next, next, finished, true));
    }

    [Theory]
    [InlineData("")]
    [InlineData(" \r\n\t")]
    [InlineData("192.0.2.12/24")]
    [InlineData("192.0.2.12/32")]
    [InlineData("192.0.2.12\n198.51.100.8/31")]
    [InlineData("192.0.2.1-12")]
    [InlineData("192.0.2.1 - 192.0.2.12")]
    [InlineData("192.0.2.1 to 192.0.2.12")]
    [InlineData("192.0.2.*")]
    [InlineData("192.0.2.1\n#198.51.100.1")]
    [InlineData("192.0.2.1,198.51.100.1")]
    [InlineData("192.0.2.1\n无效输入!\n192.0.2.2")]
    [InlineData("192.0.2.1\n192.0.2.2\0")]
    [InlineData("192.0.2.1\n127.1")]
    [InlineData("192.0.2.1\n0.0.0.0")]
    [InlineData("a.example A.EXAMPLE")]
    [InlineData("192.0.2.1 existing.EXAMPLE")]
    public void InvalidOrDuplicateTokenRejectsEntireDraft(string draft)
    {
        var result = UiBoundary.PrepareTargets(draft, false, ["existing.example"]);
        Assert.Null(result.Hosts);
        Assert.False(string.IsNullOrEmpty(result.Error));
    }

    [Fact]
    public void ExplicitHostsRoundTripThroughTheEngineParserWithoutExpansion()
    {
        var result = UiBoundary.PrepareTargets(" 192.0.2.12\tlab-1.example.\r\n198.51.100.2 ", false, []);
        Assert.Null(result.Error);
        Assert.Equal("192.0.2.12\nlab-1.example.\n198.51.100.2", result.Hosts);
        var parsed = CIDRExpander.ParseTargetList(result.Hosts);
        Assert.Equal(new[] { "192.0.2.12", "lab-1.example.", "198.51.100.2" }, parsed.Targets);
        Assert.Empty(parsed.CidrPrefixLengths);
        Assert.Empty(parsed.Rejected);
        Assert.Equal(0, parsed.TruncatedCount);
    }

    [Fact]
    public void CapacityIsCheckedBeforeReturningAnyNewHost()
    {
        var existing = Enumerable.Range(1, TargetValidator.MaxExpandedTargets - 1)
            .Select(i => $"host-{i}.example").ToArray();
        Assert.Null(UiBoundary.PrepareTargets("192.0.2.1 192.0.2.2", false, existing).Hosts);
        Assert.Equal("192.0.2.1", UiBoundary.PrepareTargets("192.0.2.1", false, existing).Hosts);
        var tooLong = "192.0.2.1".PadRight(TargetValidator.MaxExpandedTargets * 256 + 1);
        Assert.Null(UiBoundary.PrepareTargets(tooLong, false, []).Hosts);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void MonitoringBlocksBothInputPathsEvenWhenPaused(bool paused)
    {
        var snapshot = SmokePreview.Ping() with { Monitoring = true, GloballyPaused = paused };
        foreach (var draft in new[] { "192.0.2.12", "127.0.0.1" })
        {
            var result = UiBoundary.PrepareTargets(draft, snapshot.Monitoring, []);
            Assert.Null(result.Hosts);
            Assert.Contains("停止监控", result.Error);
        }
    }

    [Fact]
    public void EmptyStatisticsAloneAreNotAnExportableResult()
    {
        var sampled = SmokePreview.Ping().Items[0];
        var pending = sampled with { Stats = RollingPingStats.Empty, State = HostMonitorState.Pending };
        Assert.False(UiBoundary.HasPingResults([]));
        Assert.False(UiBoundary.HasPingResults([pending]));
        Assert.True(UiBoundary.HasPingResults([pending, sampled]));
        Assert.True(UiBoundary.HasPingResults([pending with { ResolveError = "示例解析失败" }]));
        Assert.True(UiBoundary.HasPingResults([pending with { LocalFailures = 1 }]));
    }

    [Fact]
    public void LinkStateDoesNotDependOnDhcpAddressAvailability()
    {
        var nic = SmokePreview.Network().Item1[0];
        var waiting = nic with { Current = IPv4Configuration.Dhcp };
        Assert.True(UiBoundary.LinkUp(waiting));
        Assert.Equal("等待 DHCP 地址", UiBoundary.NetworkState(waiting).Label);
        Assert.Null(UiBoundary.NetworkState(waiting).Address);
        Assert.Equal("地址状态未知", UiBoundary.NetworkState(nic with { Current = IPv4Configuration.Empty }).Label);
        Assert.Equal("IPv4 可用", UiBoundary.NetworkState(nic).Label);
        Assert.Equal("192.0.2.12", UiBoundary.NetworkState(nic).Address?.Address);
        foreach (var stale in new[] { nic with { LinkActive = null }, nic with { DevicePresent = false },
                     nic with { IPv4Enabled = false }, nic with { Enabled = false }, nic with { LinkActive = false } })
        {
            Assert.False(UiBoundary.LinkUp(stale));
            Assert.Null(UiBoundary.NetworkState(stale).Address);
            Assert.Equal(stale.LinkActive == false ? "链路已断开" : "状态未知", UiBoundary.NetworkState(stale).Label);
        }
    }

    [Theory]
    [InlineData("")]
    [InlineData("..")]
    [InlineData("../示例")]
    [InlineData(@"..\示例")]
    [InlineData(@"C:\示例")]
    [InlineData("报告:附加流")]
    [InlineData("报告.")]
    [InlineData("报告 ")]
    [InlineData("nul.log")]
    [InlineData("COM1")]
    [InlineData("lpt²")]
    public void FilenameCannotRedirectOutput(string stem)
    {
        Assert.Throws<IOException>(() => NewReport.Destination(AppContext.BaseDirectory, stem, "csv"));
    }

    [Fact]
    public void InvalidDirectoryOrExtensionIsRejected()
    {
        Assert.Throws<IOException>(() => NewReport.Destination(".", "报告", "csv"));
        Assert.Throws<IOException>(() => NewReport.Destination(AppContext.BaseDirectory, "报告", "../csv"));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ExistingAndLateArrivingFilesRemainByteIdentical(bool createdDuringWrite)
    {
        using var folder = new TestSettingsDirectory();
        var path = NewReport.Destination(folder.Root, "settings", "json");
        byte[] original = [0, 255, 1, 2, 3];
        void CreateOriginal()
        {
            using var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
            stream.Write(original);
        }
        if (!createdDuringWrite) CreateOriginal();
        var error = await Assert.ThrowsAsync<IOException>(() =>
            NewReport.WriteAsync(path, "合成报告", false, () =>
            {
                Assert.True(createdDuringWrite);
                CreateOriginal();
                return true;
            }, CancellationToken.None));
        Assert.Contains("换名", error.Message);
        Assert.Equal(original, File.ReadAllBytes(path));
        Assert.Equal(path, Assert.Single(Directory.EnumerateFileSystemEntries(folder.Root)));
    }

    [Fact]
    public async Task EmbeddedNullCannotTruncateNativeReportPath()
    {
        using var folder = new TestSettingsDirectory();
        await Assert.ThrowsAsync<IOException>(() =>
            NewReport.WriteAsync(folder.FilePath + "\0.tmp", "合成报告", false,
                () => throw new InvalidOperationException("无效路径不应进入发布阶段。"), CancellationToken.None));
        Assert.Empty(Directory.EnumerateFileSystemEntries(folder.Root));
    }

    [Fact]
    public async Task FailedCurrentCheckPreservesLateOriginalAndRemovesOnlyTemporaryFile()
    {
        using var folder = new TestSettingsDirectory();
        byte[] original = [0, 254, 2, 10];
        var failure = new InvalidOperationException("合成回调异常");
        var error = await Assert.ThrowsAsync<InvalidOperationException>(() =>
            NewReport.WriteAsync(folder.FilePath, "合成报告", false, () =>
            {
                using var file = new FileStream(folder.FilePath, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                file.Write(original);
                throw failure;
            }, CancellationToken.None));
        Assert.Same(failure, error);
        Assert.Equal(original, File.ReadAllBytes(folder.FilePath));
        Assert.Equal(folder.FilePath, Assert.Single(Directory.EnumerateFileSystemEntries(folder.Root)));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task TemporarySwapIsBlockedThroughCancellationOrPublication(bool cancel)
    {
        using var folder = new TestSettingsDirectory();
        using var cancellation = new CancellationTokenSource();
        const string report = "合成报告";
        byte[] original = [0, 255, 128, 3];
        var originalPath = folder.FilePath + ".lock";
        var moved = Path.Combine(folder.Root, "ping-top-target-groups-v1.json");
        using (var file = new FileStream(originalPath, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            file.Write(original);

        Exception? blocked = null;
        bool TrySwap()
        {
            // 写完且尚未发布时模拟另一进程。旧实现允许移走临时文件，再把合成原件放回旧名。
            var temporary = Assert.Single(Directory.EnumerateFiles(folder.Root, "*.tmp"));
            blocked = Record.Exception(() => File.Move(temporary, moved));
            if (blocked is null) File.Move(originalPath, temporary);
            if (cancel) cancellation.Cancel();
            return true;
        }

        var write = NewReport.WriteAsync(folder.FilePath, report, true, TrySwap, cancellation.Token);
        if (cancel)
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => write);
        else
            Assert.True(await write);

        Assert.NotNull(blocked);
        Assert.True((blocked.HResult & 0xffff) is 32 or 5, blocked.ToString());
        Assert.Equal(original, File.ReadAllBytes(originalPath));
        Assert.False(Path.Exists(moved));
        Assert.Empty(Directory.EnumerateFiles(folder.Root, "*.tmp"));
        if (cancel)
            Assert.False(Path.Exists(folder.FilePath));
        else
            Assert.Equal(Encoding.UTF8.GetPreamble().Concat(Encoding.UTF8.GetBytes(report)).ToArray(),
                File.ReadAllBytes(folder.FilePath));
    }

    [Fact]
    public async Task StaleOrCancelledReportLeavesNoFile()
    {
        using var folder = new TestSettingsDirectory();
        using var cancellation = new CancellationTokenSource();
        Assert.False(await NewReport.WriteAsync(folder.FilePath, "合成报告", false, () => false, cancellation.Token));
        Assert.Empty(Directory.EnumerateFileSystemEntries(folder.Root));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            NewReport.WriteAsync(folder.FilePath, "合成报告", false, () =>
            {
                cancellation.Cancel();
                return true;
            }, cancellation.Token));
        Assert.Empty(Directory.EnumerateFileSystemEntries(folder.Root));
    }

    [Theory]
    [InlineData(@"C:\reports\", 24, @"C:\reports\")]
    [InlineData(@"C:\reports\", 259, @"C:\reports\")]
    [InlineData(@"C:\reports\", 260, @"\\?\C:\reports\")]
    [InlineData(@"\\host.invalid\share\", 261, @"\\?\UNC\host.invalid\share\")]
    public void NativePathPrefixIsAppliedOnlyOnce(string root, int length, string expectedRoot)
    {
        // 仅比较字符串，绝不打开或枚举 UNC 路径。
        var name = new string('a', length - root.Length - 4) + ".txt";
        var expected = expectedRoot + name;
        Assert.Equal(expected, Win32Path.ForNativeFile(root + name));
        Assert.Equal(expected, Win32Path.ForNativeFile(expected));
    }

    [Theory]
    [InlineData(null, null, null)]
    [InlineData(243, 257, 260)]
    [InlineData(246, 260, 263)]
    [InlineData(247, 261, 264)]
    [InlineData(260, 274, 277)]
    public async Task ReportCanCancelThenPublishWithoutOverwrite(
        int? directoryLength, int? targetLength, int? temporaryLength)
    {
        using var folder = new TestReportDirectory();
        var root = folder.CreateRoot(directoryLength);
        var path = NewReport.Destination(root, "settings", "json");
        Assert.Equal(Path.Combine(root, "settings.json"), path);
        using var cancellation = new CancellationTokenSource();
        const string report = "合成报告";

        static void CheckLength(int? expected, string value)
        {
            if (expected is int length) Assert.Equal(length, value.Length);
            else Assert.InRange(value.Length, 1, 259);
        }
        CheckLength(directoryLength, root);
        CheckLength(targetLength, path);
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
            NewReport.WriteAsync(path, report, false, () =>
            {
                var temporary = Assert.Single(Directory.EnumerateFiles(root, "*.tmp"));
                CheckLength(temporaryLength, temporary);
                cancellation.Cancel();
                return true;
            }, cancellation.Token));
        Assert.Empty(Directory.EnumerateFileSystemEntries(root));

        // 在初次检查之后、按句柄改名之前，由另一个写入者抢先创建目标。
        byte[] winner = Encoding.UTF8.GetBytes("抢先创建的合成原件");
        bool raced = false;
        var late = await Assert.ThrowsAsync<IOException>(() =>
            NewReport.WriteAsync(path, "不要覆盖", false, () =>
            {
                using var first = File.Open(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                first.Write(winner);
                raced = true;
                return true;
            }, CancellationToken.None));
        Assert.True(raced);
        Assert.Contains("换名", late.Message);
        folder.AssertOnlyReport(path, winner);
        File.Delete(path);
        Assert.Empty(Directory.EnumerateFileSystemEntries(root));

        Assert.True(await NewReport.WriteAsync(path, report, false, () => true, CancellationToken.None));
        var original = Encoding.UTF8.GetBytes(report);
        folder.AssertOnlyReport(path, original);
        var error = await Assert.ThrowsAsync<IOException>(() =>
            NewReport.WriteAsync(path, "禁止覆盖", false,
                () => throw new InvalidOperationException("已有同名报告不应进入发布阶段。"), CancellationToken.None));
        Assert.Contains("换名", error.Message);
        folder.AssertOnlyReport(path, original);
        File.Delete(path);
        Assert.Empty(Directory.EnumerateFileSystemEntries(root));
    }
}
