using System.Text;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;
using Xunit;

namespace WinNetworkWorkbench.Tests;

internal sealed class TestSettingsDirectory : IDisposable
{
    public string Root { get; } = Directory.CreateDirectory(
        Path.Combine(AppContext.BaseDirectory, $"WorkbenchTests-{Guid.NewGuid():N}")).FullName;
    public string FilePath => Path.Combine(Root, "settings.json");

    public void Dispose()
    {
        if ((File.GetAttributes(Root) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("测试目录已被替换。");
        foreach (string name in new[] { "settings.json", "settings.json.lock",
            "ping-top-target-groups-v1.json", "ping-top-target-groups-v1.json.lock" })
            File.Delete(Path.Combine(Root, name));
        Directory.Delete(Root);
    }
}

internal sealed class TestReportDirectory : IDisposable
{
    private readonly DirectoryInfo _privateRoot;
    private DirectoryInfo? _child;

    public TestReportDirectory()
    {
        var temp = Path.GetTempPath();
        if (!Path.IsPathFullyQualified(temp) || temp[1] != ':' ||
            new DriveInfo(temp[..3]).DriveType != DriveType.Fixed)
            throw new IOException("报告测试仅使用本机固定磁盘上的临时目录。");
        RejectLinks(new DirectoryInfo(temp));
        // 由系统独占创建随机子目录，保留完整随机名，只在其下补齐长度。
        _privateRoot = Directory.CreateTempSubdirectory("wn-");
    }

    public string CreateRoot(int? length)
    {
        RejectLinks(_privateRoot);
        if (length is null) return _privateRoot.FullName;
        int padding = length.Value - _privateRoot.FullName.Length - 1;
        Assert.True(padding is >= 1 and <= 255, "本机临时目录长度不适合构造指定的报告路径。");
        var path = Path.Combine(_privateRoot.FullName, new string('x', padding));
        Assert.False(Path.Exists(path));
        _child = Directory.CreateDirectory(path);
        RejectLinks(_child);
        return _child.FullName;
    }

    private static void RejectLinks(DirectoryInfo directory)
    {
        if (directory.Parent is { } parent) RejectLinks(parent);
        if ((File.GetAttributes(directory.FullName) & FileAttributes.ReparsePoint) != 0)
            throw new IOException("报告测试目录不能经过重解析点。");
    }

    public void AssertOnlyReport(string path, byte[] expected)
    {
        var root = _child ?? _privateRoot;
        RejectLinks(root);
        Assert.Equal(path, Assert.Single(Directory.EnumerateFileSystemEntries(root.FullName)));
        Assert.False(File.GetAttributes(path).HasFlag(FileAttributes.ReparsePoint));
        Assert.Equal(expected, File.ReadAllBytes(path));
    }

    public void Dispose()
    {
        var root = _child ?? _privateRoot;
        RejectLinks(root);
        // 断言失败时保留未核验的现场，避免删除非空目录掩盖原始异常。
        if (root.EnumerateFileSystemInfos().Any()) return;
        _child?.Delete();
        if (_child is null || !_privateRoot.EnumerateFileSystemInfos().Any())
            _privateRoot.Delete();
    }
}

// 当前目录属于整个进程，只让这一项在其余测试集合都停止后独占执行。
[CollectionDefinition(nameof(WorkingDirectoryTests), DisableParallelization = true)]
public sealed class WorkingDirectoryCollection { }

[Collection(nameof(WorkingDirectoryTests))]
public sealed class WorkingDirectoryTests
{
    [Fact]
    public void InvalidPathCannotFallBackToSavingInTheWorkingDirectory()
    {
        using var target = new TestSettingsDirectory();
        using var working = new TestSettingsDirectory();
        var previous = Environment.CurrentDirectory;
        try
        {
            Environment.CurrentDirectory = working.Root;
            var store = new SettingsStore(target.Root + "\0");
            Assert.NotNull(store.LoadError);
            Assert.Throws<InvalidOperationException>(() =>
                store.SavePreset("a", "a", "甲", "192.0.2.1", "255.255.255.0", null));
            Assert.Empty(Directory.EnumerateFileSystemEntries(working.Root));
            Assert.Empty(Directory.EnumerateFileSystemEntries(target.Root));
        }
        finally
        {
            Environment.CurrentDirectory = previous;
        }
    }
}

public sealed class StoreExportRegressionTests : IDisposable
{
    private readonly TestSettingsDirectory _folder = new();
    public void Dispose() => _folder.Dispose();

    [Theory]
    [InlineData("")]
    [InlineData("null")]
    [InlineData("{\"savedIPv4Presets\":[")]
    [InlineData("{\"savedIPv4Presets\":null}")]
    [InlineData("{\"SavedIPv4Presets\":null}")]
    [InlineData("{\"savedIPv4Presets\":[null]}")]
    [InlineData("{\"savedIPv4Presets\":[{}]}")]
    [InlineData("{\"savedIPv4Presets\":[{\"id\":\"p\",\"serviceId\":\"a\",\"name\":\"试验\",\"address\":\"192.0.2.1\",\"mask\":\"255.0.255.0\"}]}")]
    [InlineData("{\"recentPresets\":null}")]
    [InlineData("{\"recentPresets\":{\"a\":null}}")]
    [InlineData("{\"recentPresets\":{\"a\":[null]}}")]
    [InlineData("{\"recentPresets\":{\"a\":[\"missing\"]}}")]
    [InlineData("""{"savedIPv4Presets":[{"id":"p","serviceId":"b","name":"乙","address":"192.0.2.1","mask":"255.255.255.0","router":""}],"recentPresets":{"a":["p"]}}""")]
    [InlineData("""{"savedIPv4Presets":[{"id":"p","serviceId":"a","name":"甲","address":"192.0.2.1\t","mask":"255.255.255.0","router":""}]}""")]
    [InlineData("""{"savedIPv4Presets":[{"id":"p","serviceId":"a","name":"甲","address":"192.0.2.1","mask":"\r\n255.255.255.0","router":""}]}""")]
    [InlineData("""{"savedIPv4Presets":[{"id":"p","serviceId":"a","name":"甲","address":"192.0.2.1","mask":"255.255.255.0","router":"192.0.2.2 "}]}""")]
    [InlineData("{\"interfaceAliases\":null}")]
    [InlineData("{\"interfaceAliases\":{\"a\":null}}")]
    [InlineData("{\"interfaceAliases\":{\"a\":\"甲\",\"A\":\"乙\"}}")]
    [InlineData("{\"theme\":99}")]
    [InlineData("{\"theme\":\"dark\",\"theme\":\"light\"}")]
    public void DamagedSettingsFailClosedForEveryMutation(string original)
    {
        File.WriteAllText(_folder.FilePath, original);
        var store = new SettingsStore(_folder.Root);
        Assert.NotNull(store.LoadError);
        Assert.Empty(store.Data.SavedIPv4Presets);
        Assert.Equal(WorkbenchTheme.System, store.Data.Theme);
        Assert.Throws<InvalidOperationException>(() => store.Update(d => d.Theme = WorkbenchTheme.Dark));
        Assert.Throws<InvalidOperationException>(() => store.SetAlias("a", "测试"));
        Assert.Throws<InvalidOperationException>(() => Save(store));
        Assert.Equal(original, File.ReadAllText(_folder.FilePath));
        Assert.Single(Directory.GetFileSystemEntries(_folder.Root));
    }

    [Fact]
    public void InvalidUtf8IsNotSilentlyReplacedAndBomRemainsReadable()
    {
        byte[] invalid = [.. Encoding.UTF8.GetBytes("{\"interfaceAliases\":{\"a\":\""), 0xff, .. Encoding.UTF8.GetBytes("\"}}")];
        File.WriteAllBytes(_folder.FilePath, invalid);
        var damaged = new SettingsStore(_folder.Root);
        Assert.NotNull(damaged.LoadError);
        Assert.Throws<InvalidOperationException>(() => Save(damaged));
        Assert.Equal(invalid, File.ReadAllBytes(_folder.FilePath));

        File.WriteAllText(_folder.FilePath, "{\"theme\":\"dark\",\"interfaceAliases\":{\"a\":\"甲\"}}", new UTF8Encoding(true));
        var valid = new SettingsStore(_folder.Root);
        Assert.Null(valid.LoadError);
        Assert.Equal("甲", valid.GetAlias("A"));
        Save(valid);
        Assert.Equal(WorkbenchTheme.Dark, new SettingsStore(_folder.Root).Data.Theme);
    }

    [Fact]
    public void InaccessibleDirectoryFallsBackWithoutReplacingTheFile()
    {
        File.WriteAllText(_folder.FilePath, "占位");
        var store = new SettingsStore(_folder.FilePath);
        Assert.NotNull(store.LoadError);
        Assert.True(store.Data.WinUiSidebarExpanded);
        Assert.Throws<InvalidOperationException>(() => Save(store));
        Assert.Equal("占位", File.ReadAllText(_folder.FilePath));
    }

    [Fact]
    public void OversizedSettingsRemainUntouchedEvenWhenJsonIsValid()
    {
        var original = "{}" + new string(' ', 8 * 1024 * 1024);
        File.WriteAllText(_folder.FilePath, original);
        var store = new SettingsStore(_folder.Root);
        Assert.NotNull(store.LoadError);
        Assert.Throws<InvalidOperationException>(() => Save(store));
        Assert.Equal(original, File.ReadAllText(_folder.FilePath));
    }

    [Fact]
    public void CrossAdapterRecentsAndUnnormalizedDraftsLeaveOriginalSettingsIntact()
    {
        var store = new SettingsStore(_folder.Root);
        var first = Save(store);
        var second = store.SavePreset("b", "B", "乙", " 192.0.2.2 ", "255.255.255.0", " ");
        Assert.Equal("192.0.2.2", second.Address);
        Assert.Equal("", second.Router);
        var original = File.ReadAllBytes(_folder.FilePath);

        Assert.Throws<InvalidOperationException>(() => store.RecordRecentPreset("A", second.Id));
        Assert.Throws<InvalidOperationException>(() =>
            store.SavePreset("a", "b", "丙", "192.0.2.3", "255.255.255.0", null));
        Assert.Throws<InvalidOperationException>(() => store.Update(d =>
            d.SavedIPv4Presets[0] = first with { Address = first.Address + "\t" }));
        Assert.Throws<InvalidOperationException>(() => store.Update(d =>
            d.SavedIPv4Presets[0] = first with { Router = "\n" }));

        Assert.Equal(new[] { first, second }, store.Data.SavedIPv4Presets);
        Assert.Equal(first.Id, Assert.Single(store.Data.RecentPresets["a"]));
        Assert.Equal(second.Id, Assert.Single(store.Data.RecentPresets["b"]));
        Assert.Equal(original, File.ReadAllBytes(_folder.FilePath));
    }

    [Fact]
    public void CallbackFailureAndInvalidDraftCannotLeakChanges()
    {
        var store = new SettingsStore(_folder.Root);
        var saved = Save(store);
        var original = File.ReadAllBytes(_folder.FilePath);
        Assert.Throws<FormatException>(() => store.Update(d =>
        {
            d.SavedIPv4Presets.Clear();
            d.RecentPresets["a"].Clear();
            throw new FormatException();
        }));
        Assert.Throws<InvalidOperationException>(() => store.Update(d =>
            d.SavedIPv4Presets.Add(saved with { Name = "不同名称" })));
        Assert.Throws<InvalidOperationException>(() => store.Update(d =>
            d.SavedIPv4Presets.Add(saved with { Id = "other", ServiceId = "A" })));
        Assert.Throws<InvalidOperationException>(() => store.Update(d => store.DeletePreset(saved.Id)));
        Assert.Equal(saved, Assert.Single(store.Data.SavedIPv4Presets));
        Assert.Equal(saved.Id, Assert.Single(store.Data.RecentPresets["a"]));
        Assert.Equal(original, File.ReadAllBytes(_folder.FilePath));
    }

    [Fact]
    public void ReturnedOrCapturedCollectionsDoNotMutateCommittedData()
    {
        var store = new SettingsStore(_folder.Root);
        var saved = Save(store);
        PersistedSettings? captured = null;
        store.Update(d => captured = d);
        captured!.SavedIPv4Presets.Clear();
        store.Read(d => d.RecentPresets["a"]).Clear();
        store.Data.InterfaceAliases["a"] = "不应保存";
        store.Update(d => d.WinUiSidebarExpanded = false);
        var reloaded = new SettingsStore(_folder.Root);
        Assert.Null(reloaded.LoadError);
        Assert.Null(reloaded.GetAlias("A"));
        Assert.False(reloaded.Data.WinUiSidebarExpanded);
        Assert.Equal(saved, Assert.Single(reloaded.Data.SavedIPv4Presets));
        Assert.Equal(saved.Id, Assert.Single(reloaded.Data.RecentPresets["A"]));
    }

    [Fact]
    public void StaleFirstSaveAndStaleEditNeverOverwriteAnotherInstance()
    {
        var writer = new SettingsStore(_folder.Root);
        var empty = new SettingsStore(_folder.Root);
        var saved = Save(writer);
        Assert.Throws<InvalidOperationException>(() => empty.SetAlias("a", "旧视图"));
        Assert.Null(empty.GetAlias("a"));

        var stale = new SettingsStore(_folder.Root);
        var renamed = writer.RenamePreset(saved.Id, "乙");
        var current = File.ReadAllBytes(_folder.FilePath);
        Assert.Throws<InvalidOperationException>(() => stale.EditPreset(saved.Id, "旧", "192.0.2.2", "255.255.255.0", null));
        Assert.Throws<InvalidOperationException>(() => stale.DeletePreset(saved.Id));
        Assert.Throws<InvalidOperationException>(() => stale.Update(d => d.Theme = WorkbenchTheme.Dark));
        Assert.Equal(saved, Assert.Single(stale.Data.SavedIPv4Presets));
        Assert.Equal(saved.Id, Assert.Single(stale.Data.RecentPresets["a"]));
        Assert.Equal(WorkbenchTheme.System, stale.Data.Theme);
        Assert.Equal(current, File.ReadAllBytes(_folder.FilePath));
        Assert.Equal(renamed, Assert.Single(new SettingsStore(_folder.Root).Data.SavedIPv4Presets));
        Assert.Empty(Directory.EnumerateFiles(_folder.Root, "*.tmp"));
    }

    [Fact]
    public void ExternalDamageOrDeletionAfterLoadCannotBeRepairedBySavingDefaults()
    {
        var store = new SettingsStore(_folder.Root);
        var saved = Save(store);
        File.WriteAllText(_folder.FilePath, "{");
        Assert.Throws<InvalidOperationException>(() => store.DeletePreset(saved.Id));
        Assert.Equal("{", File.ReadAllText(_folder.FilePath));
        File.Delete(_folder.FilePath);
        Assert.Throws<InvalidOperationException>(() => store.DeletePreset(saved.Id));
        Assert.False(File.Exists(_folder.FilePath));
        Assert.Equal(saved, Assert.Single(store.Data.SavedIPv4Presets));
        Assert.Empty(Directory.EnumerateFiles(_folder.Root, "*.tmp"));
    }

    [Fact]
    public void LongBuildPathDoesNotLeaveVerifiedBackupOrTemporaryFiles()
    {
        if (!OperatingSystem.IsWindows()) return;
        var child = Path.Combine(_folder.Root, "long-" + new string('a', 145));
        var root = Directory.CreateDirectory(child).FullName;
        var path = Path.Combine(root, "ping-top-target-groups-v1.json");
        try
        {
            Assert.True(path.Length + 37 >= 260);
            var storage = new PingTopTargetGroupStorage(root);
            storage.Save([new("id", "初始", ["192.0.2.1"])]);
            var group = Assert.Single(storage.Load(out var version));
            storage.Save([group with { Name = "新的" }], version);
            Assert.Equal("新的", Assert.Single(storage.Load()).Name);
            Assert.Empty(Directory.GetFiles(root, "*.tmp"));
            Assert.Empty(Directory.GetFiles(root, "*.bak"));
        }
        finally
        {
            if ((File.GetAttributes(root) & FileAttributes.ReparsePoint) != 0)
                throw new IOException("长路径测试目录已被替换。");
            File.Delete(path);
            File.Delete(path + ".lock");
            Directory.Delete(root);
        }
    }

    [Fact]
    public void GroupEditAfterComparisonKeepsTheActualDisplacedBytesAndRejectsStaleRetry()
    {
        var storage = new PingTopTargetGroupStorage(_folder.Root);
        var path = Path.Combine(_folder.Root, "ping-top-target-groups-v1.json");
        storage.Save([new("id", "old", ["192.0.2.1"])]);
        var group = Assert.Single(storage.Load(out var version));
        var original = File.ReadAllBytes(path);
        var external = Encoding.UTF8.GetBytes(Encoding.UTF8.GetString(original).Replace("old", "new"));
        Assert.Equal(original.Length, external.Length);
        Assert.False(original.AsSpan().SequenceEqual(external));
        // 原地改写保留文件身份，只有复核实际换出的字节才能发现冲突。
        storage.BeforeCommit = () => File.WriteAllBytes(path, external);
        var error = Assert.Throws<InvalidOperationException>(() =>
            storage.Save([group with { Name = "本地" }], version));
        var backup = Assert.Single(Directory.GetFiles(_folder.Root, "ping-top-target-groups-v1.json.*.bak"));
        Assert.Contains("冲突", error.Message);
        Assert.Contains(Path.GetFileName(backup), error.Message);
        Assert.Equal(external, File.ReadAllBytes(backup));
        Assert.Equal("本地", Assert.Single(new PingTopTargetGroupStorage(_folder.Root).Load()).Name);
        storage.BeforeCommit = null;
        Assert.Throws<InvalidOperationException>(() => storage.Save([], version));
        Assert.Equal("本地", Assert.Single(storage.Load(out var refreshed)).Name);
        Assert.NotEqual(version, refreshed);
        storage.Save([], refreshed);
        Assert.Equal(external, File.ReadAllBytes(backup));
        Assert.Empty(Directory.GetFiles(_folder.Root, "*.tmp"));
        File.Delete(backup);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void FirstCreationRaceCannotOverwriteAnExternalFile(bool groups)
    {
        var path = groups ? Path.Combine(_folder.Root, "ping-top-target-groups-v1.json") : _folder.FilePath;
        byte[] external = [0xff, 0x01, 0x02];
        void CreateExternal() => File.WriteAllBytes(path, external);
        if (groups)
        {
            var storage = new PingTopTargetGroupStorage(_folder.Root) { BeforeCommit = CreateExternal };
            Assert.Empty(storage.Load(out var version));
            Assert.ThrowsAny<IOException>(() => storage.Save([], version));
        }
        else
        {
            var store = new SettingsStore(_folder.Root) { BeforeCommit = CreateExternal };
            Assert.ThrowsAny<IOException>(() => store.SetAlias("a", "本地"));
            Assert.Null(store.GetAlias("a"));
        }
        Assert.Equal(external, File.ReadAllBytes(path));
        Assert.Empty(Directory.GetFiles(_folder.Root, "*.tmp"));
        Assert.Empty(Directory.GetFiles(_folder.Root, "*.bak"));
    }

    [Fact]
    public void RepeatedSavesRemoveOnlyTheirOwnVerifiedFiles()
    {
        var settings = new SettingsStore(_folder.Root);
        var groups = new PingTopTargetGroupStorage(_folder.Root);
        var unrelated = _folder.FilePath + $".{Guid.NewGuid():N}.bak";
        File.WriteAllText(unrelated, "外部备份");
        for (int i = 0; i < 5; i++)
        {
            settings.SetAlias("a", $"接口{i}");
            groups.Save([new("id", $"目标组{i}", ["192.0.2.1"])]);
        }
        Assert.Equal("接口4", new SettingsStore(_folder.Root).GetAlias("a"));
        Assert.Equal("目标组4", Assert.Single(new PingTopTargetGroupStorage(_folder.Root).Load()).Name);
        Assert.Empty(Directory.GetFiles(_folder.Root, "*.tmp"));
        Assert.Equal(unrelated, Assert.Single(Directory.GetFiles(_folder.Root, "*.bak")));
        Assert.Equal("外部备份", File.ReadAllText(unrelated));
        File.Delete(unrelated);
    }

    [Fact]
    public void LockedDestinationCleansTemporaryFileAndPreservesOriginal()
    {
        var store = new SettingsStore(_folder.Root);
        var saved = Save(store);
        var original = File.ReadAllBytes(_folder.FilePath);
        // Windows 允许比对内容但禁止替换，其他平台在比对时阻止打开。
        var share = OperatingSystem.IsWindows() ? FileShare.Read : FileShare.None;
        using (var reader = File.Open(_folder.FilePath, FileMode.Open, FileAccess.Read, share))
        {
            var failure = Record.Exception(() => store.RenamePreset(saved.Id, "乙"));
            Assert.True(failure is IOException or UnauthorizedAccessException);
        }
        Assert.Equal(saved, Assert.Single(store.Data.SavedIPv4Presets));
        Assert.Equal(original, File.ReadAllBytes(_folder.FilePath));
        Assert.Empty(Directory.EnumerateFiles(_folder.Root, "*.tmp"));
        store.RenamePreset(saved.Id, "乙");
        Assert.Equal("乙", Assert.Single(new SettingsStore(_folder.Root).Data.SavedIPv4Presets).Name);
    }

    [Fact]
    public void LockContentionPreservesDiskAndMemoryAndAllowsRetry()
    {
        var store = new SettingsStore(_folder.Root);
        var saved = Save(store);
        var original = File.ReadAllBytes(_folder.FilePath);
        using (var gate = new FileStream(_folder.FilePath + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
        {
            Assert.ThrowsAny<IOException>(() => store.DeletePreset(saved.Id));
            Assert.ThrowsAny<IOException>(() => store.SetAlias("a", "甲"));
            Assert.ThrowsAny<IOException>(() => store.SavePreset("a", "a", "乙", "192.0.2.2", "255.255.255.0", null));
        }
        Assert.Equal(original, File.ReadAllBytes(_folder.FilePath));
        Assert.Equal(saved, Assert.Single(store.Data.SavedIPv4Presets));
        Assert.Equal(saved.Id, Assert.Single(store.Data.RecentPresets["a"]));
        Assert.Null(store.GetAlias("a"));
        store.SetAlias("a", "乙");
        Assert.Equal("乙", new SettingsStore(_folder.Root).GetAlias("A"));
    }

    private static IPv4Preset Save(SettingsStore store) =>
        store.SavePreset("a", "a", "甲", "192.0.2.1", "255.255.255.0", null);

    private static DiagnosticReportPayload Report(string header, string value) =>
        new(DateTimeOffset.UnixEpoch, "测试", "合成数据", 1, [header, "缺列"],
            [new DiagnosticReportRow(new() { [header] = value })], [], ReportExporter.FixedDisclaimer);

    [Theory]
    [InlineData("=1+1")]
    [InlineData("+2")]
    [InlineData("-3")]
    [InlineData("@测试")]
    [InlineData("  =1")]
    [InlineData("\t+2")]
    [InlineData("\uFEFF\u200B@测试")]
    [InlineData("\u00a0－3")]
    [InlineData("＝1")]
    public void CsvProtectsHeadersAndValuesButJsonPreservesOriginal(string input)
    {
        var report = Report(input, input);
        Assert.Equal($"'{input},缺列\r\n'{input},\r\n", ReportExporter.ToCsv(report));
        var copy = JsonSerializer.Deserialize<DiagnosticReportPayload>(ReportExporter.ToJson(report), SettingsStore.JsonOptions);
        Assert.Equal(input, Assert.Single(copy!.Rows).Cells[input]);
    }

    [Fact]
    public void CsvQuotesOnlyWhenNeededAndKeepsEmbeddedLineBreaks()
    {
        Assert.Equal("正常,缺列\r\n192.0.2.1,\r\n", ReportExporter.ToCsv(Report("正常", "192.0.2.1")));
        var report = Report("甲,乙", "\r\n=1,\"备注\"\r末行");
        Assert.Equal("\"甲,乙\",缺列\r\n\"'\r\n=1,\"\"备注\"\"\r末行\",\r\n", ReportExporter.ToCsv(report));
        Assert.Equal("备注,缺列\r\n\"甲\r\n乙\",\r\n", ReportExporter.ToCsv(Report("备注", "甲\r\n乙")));
    }

    [Fact]
    public void MarkdownKeepsUntrustedFieldsOnOneLineAndEscapesMarkup()
    {
        var report = Report("甲|乙", "a\\b|\r\n<标签>") with
        {
            LocalContextSummary = "接口\r# 标题",
            Conclusions = ["[文本](目标)\n下一行"]
        };
        var markdown = ReportExporter.ToMarkdown(report);
        Assert.Contains("| 甲\\|乙 | 缺列 |", markdown);
        Assert.Contains("| a\\\\b\\| &lt;标签&gt; | — |", markdown);
        Assert.Contains("接口 # 标题", markdown);
        Assert.Contains("\\[文本\\](目标) 下一行", markdown);
    }
}
