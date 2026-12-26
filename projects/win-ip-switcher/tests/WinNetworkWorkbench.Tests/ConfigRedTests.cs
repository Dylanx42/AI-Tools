using System.Buffers.Binary;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Services;
using WinNetworkWorkbench.Core.Validation;
using Xunit;
using Inventory = WinNetworkWorkbench.Core.Services.WindowsAdapterInventory;
using Options32 = WinNetworkWorkbench.Core.Native.IpHelperNative.IP_OPTION_INFORMATION32;

namespace WinNetworkWorkbench.Tests;

public sealed class ConfigRedTests
{
    [Theory]
    [InlineData("""{"theme":"dark","future":{"version":2}}""")]
    [InlineData("""{"savedIPv4Presets":[{"id":"p","serviceId":"a","name":"测试","address":"192.0.2.1","mask":"255.255.255.0","router":"","future":true}]}""")]
    public void UnknownSettingsBlockWritesWithoutChangingBytes(string json)
    {
        using var folder = new TestSettingsDirectory();
        byte[] original = [.. Encoding.UTF8.GetPreamble(), .. Encoding.UTF8.GetBytes(json)];
        File.WriteAllBytes(folder.FilePath, original);
        // 共享选项仍可读，拒绝原因限定为设置中不能回写的字段。
        Assert.NotNull(JsonSerializer.Deserialize<PersistedSettings>(json, SettingsStore.JsonOptions));
        var store = new SettingsStore(folder.Root);
        Assert.NotNull(store.LoadError);
        Assert.Throws<InvalidOperationException>(() => store.Update(d => d.Theme = WorkbenchTheme.Light));
        Assert.Throws<InvalidOperationException>(() => store.SetAlias("a", "别名"));
        Assert.Equal(original, File.ReadAllBytes(folder.FilePath));
        Assert.Single(Directory.GetFileSystemEntries(folder.Root));
    }

    [Theory]
    [InlineData("")]
    [InlineData(" ")]
    [InlineData(@"C:relative")]
    public void MissingOrRelativeSettingsRootCannotBecomeWorkingDirectory(string root)
    {
        foreach (var store in new[] { new SettingsStore(null, () => root), new SettingsStore(root) })
        {
            Assert.NotNull(store.LoadError);
            Assert.Empty(store.StorageDirectory);
            Assert.Throws<InvalidOperationException>(() => store.SetAlias("a", "别名"));
        }
    }

    [Fact]
    public void RelativeOverrideCannotReadOrReplaceExistingSettings()
    {
        using var folder = new TestSettingsDirectory();
        var bytes = Encoding.UTF8.GetBytes("""{"theme":"dark"}""");
        File.WriteAllBytes(folder.FilePath, bytes);
        string relative = Path.GetRelativePath(Environment.CurrentDirectory, folder.Root);
        Assert.False(Path.IsPathFullyQualified(relative));
        var store = new SettingsStore(relative);
        Assert.NotNull(store.LoadError);
        Assert.Equal(WorkbenchTheme.System, store.Data.Theme);
        Assert.Throws<InvalidOperationException>(() => store.SetAlias("a", "别名"));
        Assert.Equal(bytes, File.ReadAllBytes(folder.FilePath));
        Assert.Single(Directory.GetFileSystemEntries(folder.Root));
    }

    [Fact]
    public void DirectoryLookupFailureDoesNotEscapeConstructor()
    {
        var store = new SettingsStore(null, () => throw new UnauthorizedAccessException());
        Assert.NotNull(store.LoadError);
        Assert.Empty(store.StorageDirectory);
        Assert.Throws<InvalidOperationException>(() => store.Update(d => d.Theme = WorkbenchTheme.Light));
    }

    [Fact]
    public void SameLengthExternalEditSurvivesRejectedSave()
    {
        using var folder = new TestSettingsDirectory();
        var store = new SettingsStore(folder.Root);
        store.SetAlias("a", "old");
        var before = File.ReadAllBytes(folder.FilePath);
        var external = Encoding.UTF8.GetBytes(Encoding.UTF8.GetString(before).Replace("old", "new"));
        Assert.Equal(before.Length, external.Length);
        Assert.False(before.AsSpan().SequenceEqual(external));
        File.WriteAllBytes(folder.FilePath, external);
        Assert.Throws<InvalidOperationException>(() => store.SetAlias("a", "本地"));
        Assert.Equal("old", store.GetAlias("a"));
        Assert.Equal(external, File.ReadAllBytes(folder.FilePath));
        Assert.Empty(Directory.EnumerateFiles(folder.Root, "*.tmp"));
    }

    private static void SwapStagedFile(string temporary, byte[] external)
    {
        // 先创建独立文件，确保两个文件曾同时存在，避免复用文件标识。
        var incoming = Path.ChangeExtension(temporary, "incoming");
        using (var file = File.Open(incoming, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            file.Write(external);
        File.Move(incoming, temporary, overwrite: true);
    }

    [Theory]
    [InlineData(false, true, false)]
    [InlineData(true, true, false)]
    [InlineData(false, true, true)]
    [InlineData(true, true, true)]
    [InlineData(false, false, false)]
    [InlineData(true, false, false)]
    public void ChangedStagingFileIsPreservedWithoutPublishingDraft(bool existing, bool swap, bool identical)
    {
        if (identical && !OperatingSystem.IsWindows()) return;
        using var folder = new TestSettingsDirectory();
        var store = new SettingsStore(folder.Root);
        if (existing) store.SetAlias("a", "原件");
        var original = existing ? File.ReadAllBytes(folder.FilePath) : null;
        string temporary = "";
        byte[] external = [];
        store.BeforeCommit = () =>
        {
            temporary = Assert.Single(Directory.GetFiles(folder.Root, "settings.json.*.tmp"));
            external = File.ReadAllBytes(temporary);
            if (!identical) external[0] ^= 1;
            if (swap) SwapStagedFile(temporary, external);
            else File.WriteAllBytes(temporary, external);
        };

        var error = Assert.Throws<InvalidOperationException>(() => store.SetAlias("a", "草稿"));
        Assert.Contains("冲突", error.Message);
        Assert.Contains(Path.GetFileName(temporary), error.Message);
        Assert.Equal(external, File.ReadAllBytes(temporary));
        Assert.Equal(existing ? "原件" : null, store.GetAlias("a"));
        if (original is null) Assert.False(Path.Exists(folder.FilePath));
        else Assert.Equal(original, File.ReadAllBytes(folder.FilePath));
        Assert.Empty(Directory.GetFiles(folder.Root, "*.bak"));
        File.Delete(temporary);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(false, true)]
    [InlineData(true, true)]
    public void LastMomentStagingChangeCannotReportSuccess(bool existing, bool identical)
    {
        if (identical && !OperatingSystem.IsWindows()) return;
        using var folder = new TestSettingsDirectory();
        byte[]? original = existing ? [1, 2] : null;
        if (original is not null) File.WriteAllBytes(folder.FilePath, original);
        byte[] next = [3, 4];
        byte[] external = identical ? next : [5, 6];
        void ChangeAfterCheck()
        {
            var temporary = Assert.Single(Directory.GetFiles(folder.Root, "settings.json.*.tmp"));
            if (identical) SwapStagedFile(temporary, external);
            else File.WriteAllBytes(temporary, external);
        }

        var error = Assert.Throws<InvalidOperationException>(() =>
            LocalFileSave.Save(folder.FilePath, original, next, "设置", beforeCommit: null, afterStageCheck: ChangeAfterCheck));
        Assert.Contains("冲突", error.Message);
        Assert.Contains("settings.json", error.Message);
        Assert.Equal(external, File.ReadAllBytes(folder.FilePath));
        if (original is null)
        {
            Assert.DoesNotContain("备份", error.Message);
            Assert.Empty(Directory.GetFiles(folder.Root, "*.bak"));
            return;
        }
        var backup = Assert.Single(Directory.GetFiles(folder.Root, "settings.json.*.bak"));
        Assert.Contains(Path.GetFileName(backup), error.Message);
        Assert.Equal(original, File.ReadAllBytes(backup));
        File.Delete(backup);
    }

    [Fact]
    public void FailedMoveReportsAndPreservesUnverifiedTemporaryFile()
    {
        using var folder = new TestSettingsDirectory();
        byte[] next = [1, 2];
        byte[] external = OperatingSystem.IsWindows() ? next : [3, 4];
        byte[] winner = [5, 6];
        void Compete()
        {
            SwapStagedFile(Assert.Single(Directory.GetFiles(folder.Root, "settings.json.*.tmp")), external);
            File.WriteAllBytes(folder.FilePath, winner);
        }

        var error = Assert.Throws<IOException>(() =>
            LocalFileSave.Save(folder.FilePath, null, next, "设置", beforeCommit: null, afterStageCheck: Compete));
        var temporary = Assert.Single(Directory.GetFiles(folder.Root, "settings.json.*.tmp"));
        Assert.Contains(Path.GetFileName(temporary), error.Message);
        Assert.IsAssignableFrom<IOException>(error.InnerException);
        Assert.Equal(external, File.ReadAllBytes(temporary));
        Assert.Equal(winner, File.ReadAllBytes(folder.FilePath));
        File.Delete(temporary);
    }

    [Fact]
    public void VerifiedCreationAndReplacementPublishReloadableSettings()
    {
        using var folder = new TestSettingsDirectory();
        var store = new SettingsStore(folder.Root);
        foreach (var alias in new[] { "初次", "更新" })
        {
            store.SetAlias("a", alias);
            Assert.Equal(alias, store.GetAlias("a"));
            Assert.Equal(alias, new SettingsStore(folder.Root).GetAlias("a"));
            Assert.Empty(Directory.GetFiles(folder.Root, "*.tmp"));
            Assert.Empty(Directory.GetFiles(folder.Root, "*.bak"));
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void SettingsReplacementAfterComparisonPreservesBothVersionsWithoutPublishingDraft(bool identical)
    {
        // 换入字节相同的新文件时，只有 Windows 文件标识能区分两个原件。
        if (identical && !OperatingSystem.IsWindows()) return;
        using var folder = new TestSettingsDirectory();
        var store = new SettingsStore(folder.Root);
        store.SetAlias("a", "old");
        var original = File.ReadAllBytes(folder.FilePath);
        var external = identical ? original : Encoding.UTF8.GetBytes(Encoding.UTF8.GetString(original).Replace("old", "new"));
        Assert.Equal(original.Length, external.Length);
        Assert.Equal(identical, original.AsSpan().SequenceEqual(external));
        store.BeforeCommit = () =>
        {
            var incoming = Path.Combine(folder.Root, "incoming.json");
            File.WriteAllBytes(incoming, external);
            File.Move(incoming, folder.FilePath, overwrite: true);
        };

        var error = Assert.Throws<InvalidOperationException>(() => store.SetAlias("a", "本地"));
        var backup = Assert.Single(Directory.GetFiles(folder.Root, "settings.json.*.bak"));
        Assert.Contains("冲突", error.Message);
        Assert.Contains(Path.GetFileName(backup), error.Message);
        Assert.Equal(external, File.ReadAllBytes(backup));
        Assert.Equal("old", store.GetAlias("a"));
        Assert.Equal("本地", new SettingsStore(folder.Root).GetAlias("a"));
        store.BeforeCommit = null;
        Assert.Throws<InvalidOperationException>(() => store.SetAlias("a", "再次提交"));
        Assert.Equal(external, File.ReadAllBytes(backup));
        Assert.Empty(Directory.GetFiles(folder.Root, "*.tmp"));
        File.Delete(backup);
    }

    [Fact]
    public async Task TwoWritersOnSameSnapshotCannotBothCommit()
    {
        using var folder = new TestSettingsDirectory();
        var a = new SettingsStore(folder.Root);
        var b = new SettingsStore(folder.Root);
        var start = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        async Task<Exception?> Write(SettingsStore store, string alias)
        {
            await start.Task;
            return Record.Exception(() => store.SetAlias("a", alias));
        }
        var first = Write(a, "甲");
        var second = Write(b, "乙");
        start.SetResult(true);
        var results = await Task.WhenAll(first, second);
        Assert.Single(results, e => e is null);
        Assert.Single(results, e => e is IOException or InvalidOperationException);
        var winner = results[0] is null ? a : b;
        var loser = results[0] is null ? b : a;
        Assert.Null(loser.GetAlias("a"));
        Assert.Equal(results[0] is null ? "甲" : "乙", winner.GetAlias("a"));
        Assert.Equal(winner.GetAlias("a"), new SettingsStore(folder.Root).GetAlias("a"));
        Assert.Empty(Directory.EnumerateFiles(folder.Root, "*.tmp"));
    }

    private const string Id = "{00000000-0000-0000-0000-000000000001}";
    private const string Address = "192.0.2.10";
    private const string Other = "192.0.2.11";
    private const string Mask = "255.255.255.0";
    private static readonly DateTimeOffset Now = DateTimeOffset.FromUnixTimeSeconds(2_200_000_000);
    private static readonly (string, string, PrefixOrigin, SuffixOrigin) Dynamic =
        (Address, Mask, PrefixOrigin.Dhcp, SuffixOrigin.OriginDhcp);

    private static InterfaceRuntimeKind State(IPv4Configuration current, DateTimeOffset? expiry = null)
    {
        var adapter = new AdapterService(Id, 7, 1, "合成网卡", "", "", true, true, IPv4Configuration.Dhcp,
            current, false, true, null, true, true, Now.AddMinutes(-1), expiry);
        return Inventory.DescribeRuntime(adapter, true, Now).Kind;
    }

    [Fact]
    public void StaticSecondaryCannotBorrowDhcpLease()
    {
        var manual = (Other, "255.255.0.0", PrefixOrigin.Manual, SuffixOrigin.Manual);
        var current = Inventory.SelectDhcpAddress([manual, Dynamic]);
        Assert.Equal(Address, current.Address);
        Assert.Equal(Mask, current.SubnetMask);
        Assert.Equal(current, Inventory.SelectDhcpAddress([Dynamic, manual]));
        Assert.Equal(InterfaceRuntimeKind.Ready, State(current, Now.AddMinutes(1)));
        Assert.Equal(InterfaceRuntimeKind.NoLease, State(Inventory.SelectDhcpAddress([])));

        foreach (var uncertain in new[]
        {
            Inventory.SelectDhcpAddress([manual]),
            Inventory.SelectDhcpAddress([(Other, Mask, PrefixOrigin.Dhcp, SuffixOrigin.Manual)]),
            Inventory.SelectDhcpAddress([Dynamic, (Other, Mask, PrefixOrigin.Dhcp, SuffixOrigin.OriginDhcp)])
        })
        {
            Assert.Empty(uncertain.Address);
            Assert.Equal(InterfaceRuntimeKind.Unknown, State(uncertain, Now.AddMinutes(1)));
        }
    }

    private static AdapterLeaseInfo NativeLease(string address, ulong nextAddress = 0)
    {
        var row = new byte[704];
        Encoding.ASCII.GetBytes(Id.AsSpan(), row.AsSpan(12));
        BinaryPrimitives.WriteUInt32LittleEndian(row.AsSpan(416), 7);
        BinaryPrimitives.WriteUInt32LittleEndian(row.AsSpan(424), 1);
        BinaryPrimitives.WriteUInt64LittleEndian(row.AsSpan(440), nextAddress);
        Encoding.ASCII.GetBytes(address.AsSpan(), row.AsSpan(448, 16));
        BinaryPrimitives.WriteInt64LittleEndian(row.AsSpan(688), Now.AddMinutes(-1).ToUnixTimeSeconds());
        BinaryPrimitives.WriteInt64LittleEndian(row.AsSpan(696), Now.AddMinutes(1).ToUnixTimeSeconds());
        return IpHelperNative.ParseLeases(row, 0x100000000)[Id];
    }

    [Fact]
    public void DifferentAddressOrInterfaceCannotUseNativeOrCachedLease()
    {
        var lease = NativeLease(Address);
        var current = Inventory.SelectDhcpAddress([Dynamic]);
        var match = Inventory.MatchLease(Id, 7, Address, lease, _ => throw new InvalidOperationException());
        Assert.Equal(InterfaceRuntimeKind.Ready, State(current, match.Expire));
        foreach (var conflict in new[]
        {
            NativeLease(Other), lease with { InterfaceIndex = 8 }, lease with { AdapterGuid = "其他接口" },
            lease with { DhcpEnabled = false }
        })
        {
            var rejected = Inventory.MatchLease(Id, 7, Address, conflict, _ => throw new InvalidOperationException());
            Assert.Null(rejected.Start);
            Assert.Null(rejected.Expire);
            Assert.Equal(InterfaceRuntimeKind.Unknown, State(current, rejected.Expire));
        }
    }

    [Fact]
    public void ReusedInterfaceIdentityRequiresRefreshEvenWithValidLease()
    {
        var current = Inventory.SelectDhcpAddress([Dynamic]);
        var original = new AdapterService(Id, 7, 1, "合成网卡", "", "", true, true, IPv4Configuration.Dhcp,
            current, false, true, null, true, true, Now.AddMinutes(-1), Now.AddMinutes(1));
        Assert.Equal(InterfaceRuntimeKind.Ready, Inventory.DescribeRuntime(original, true, Now, original).Kind);
        foreach (var changed in new[] { original with { InterfaceIndex = 8 }, original with { InterfaceLuid = 2 } })
            Assert.Equal(InterfaceRuntimeKind.Unknown, Inventory.DescribeRuntime(changed, true, Now, original).Kind);
    }

    [Fact]
    public void MultiAddressLeaseRequiresMatchingRegistryAddressAndUsesItsTimes()
    {
        foreach (var lease in new[] { NativeLease(Address, ulong.MaxValue), NativeLease("1234567890123456") })
        {
            Assert.Null(lease.SingleAddress);
            var mismatch = Inventory.MatchLease(Id, 7, Address, lease, _ => (Other, Now, Now.AddHours(1)));
            Assert.Null(mismatch.Start);
            Assert.Null(mismatch.Expire);
            var confirmed = Inventory.MatchLease(Id, 7, Address, lease, _ => (Address, Now, Now.AddHours(1)));
            Assert.Equal(Now, confirmed.Start);
            Assert.Equal(Now.AddHours(1), confirmed.Expire);
        }
    }

    [Fact]
    public void AbsoluteNamesStayDistinctFromSuffixSearchNames()
    {
        var parsed = CIDRExpander.ParseTargetList("printer. printer PRINTER. host.example.");
        Assert.Equal(["printer.", "printer", "host.example."], parsed.Targets);
        Assert.Equal(1, parsed.DuplicateCount);
        Assert.Empty(parsed.Rejected);
        foreach (var target in parsed.Targets)
            Assert.Equal(target, TargetValidator.ValidateHostOrIP($" {target} ").Normalized);
        foreach (var bad in new[] { ".", "printer..", "192.0.2.1.", "0x7f000001." })
            Assert.Null(TargetValidator.ValidateHostOrIP(bad).Normalized);
    }

    [Fact]
    public void CharacterAndTokenLimitsStopBeforeTheTail()
    {
        var tooLong = CIDRExpander.ParseTargetList("a" + new string(' ', CIDRExpander.MaxInputChars));
        Assert.Empty(tooLong.Targets);
        Assert.Contains("整段未处理", Assert.Single(tooLong.Rejected).Reason);

        var many = string.Concat(Enumerable.Repeat("a ", CIDRExpander.MaxTokens));
        var parsed = CIDRExpander.ParseTargetList(many + "192.0.2.0/24");
        Assert.Equal("a", Assert.Single(parsed.Targets));
        Assert.Equal(CIDRExpander.MaxTokens - 1, parsed.DuplicateCount);
        Assert.Empty(parsed.CidrPrefixLengths);
        Assert.Contains("剩余输入未处理", Assert.Single(parsed.Rejected).Reason);
    }

    [Fact]
    public void FullListStopsInsideRangeWithoutExpandingLaterRanges()
    {
        var parsed = CIDRExpander.ParseTargetList("192.0.2.0/24 198.51.100.0/24 invalid!", 2);
        Assert.Equal(["192.0.2.1", "192.0.2.2"], parsed.Targets);
        Assert.Equal(252, parsed.TruncatedCount);
        Assert.Equal(24, Assert.Single(parsed.CidrPrefixLengths));
        Assert.Contains("未处理", Assert.Single(parsed.Rejected).Reason);

        var full = CIDRExpander.ParseTargetList("192.0.2.0/24", 1, new HashSet<string> { "host" });
        Assert.Empty(full.Targets);
        Assert.Equal(254, full.TruncatedCount);
        Assert.Empty(full.CidrPrefixLengths);
        Assert.Contains("未处理", Assert.Single(full.Rejected).Reason);
    }

    [Fact]
    public void EquivalentRangesConsumeBudgetEvenWhenAllHostsAreDuplicates()
    {
        const int count = 1022;
        int acceptedRanges = CIDRExpander.MaxCidrHosts / count;
        var input = string.Concat(Enumerable.Repeat("192.0.0.0/22 192.0.2.1/22 ", acceptedRanges)) + "tail.example";
        var parsed = CIDRExpander.ParseTargetList(input);
        Assert.Equal(count, parsed.Targets.Count);
        Assert.Equal(acceptedRanges, parsed.CidrPrefixLengths.Count);
        Assert.Equal((acceptedRanges - 1) * count, parsed.DuplicateCount);
        Assert.DoesNotContain("tail.example", parsed.Targets);
        Assert.Contains("累计展开", Assert.Single(parsed.Rejected).Reason);
    }

    [Fact]
    public void ExactCidrBudgetAcceptsLastRangeButStopsAtNextToken()
    {
        // /31 包含两个地址，重复网段按两个地址扣减预算。
        var input = string.Concat(Enumerable.Repeat("192.0.2.0/31 ", CIDRExpander.MaxCidrHosts / 2));
        var exact = CIDRExpander.ParseTargetList(input);
        Assert.Empty(exact.Rejected);
        Assert.Equal(CIDRExpander.MaxCidrHosts - 2, exact.DuplicateCount);
        var excess = CIDRExpander.ParseTargetList(input + "tail.example");
        Assert.Equal(["192.0.2.0", "192.0.2.1"], excess.Targets);
        Assert.Contains("累计展开", Assert.Single(excess.Rejected).Reason);
    }

    [Fact]
    public void IcmpRequestOptionsKeep32BitSlotOnX64()
    {
        Assert.Equal(8, Marshal.SizeOf<Options32>());
        Assert.Equal(0, Marshal.OffsetOf<Options32>(nameof(Options32.Ttl)).ToInt32());
        Assert.Equal(1, Marshal.OffsetOf<Options32>(nameof(Options32.Tos)).ToInt32());
        Assert.Equal(2, Marshal.OffsetOf<Options32>(nameof(Options32.Flags)).ToInt32());
        Assert.Equal(3, Marshal.OffsetOf<Options32>(nameof(Options32.OptionsSize)).ToInt32());
        Assert.Equal(4, Marshal.OffsetOf<Options32>(nameof(Options32.OptionsData)).ToInt32());
    }
}
