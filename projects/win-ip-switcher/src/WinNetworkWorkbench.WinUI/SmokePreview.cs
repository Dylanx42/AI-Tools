using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Desktop;

// 仅构造内存快照。选页参数不作为地址、路径或探测输入。
internal static class SmokePreview
{
    // null 是普通桌面启动。任何不受支持的参数都拒绝启动，避免演示意外进入真实桌面。
    internal const int InvalidPage = -1;
    public static int? ParsePage(string[] args)
    {
        if (args.Length == 1) return null;
        if (args.Length is < 2 or > 3) return InvalidPage;
        bool smoke = false;
        int? page = null;
        const string prefix = "--smoke-page=";
        foreach (var arg in args.Skip(1))
        {
            if (!smoke && arg.Equals("--smoke-test", StringComparison.OrdinalIgnoreCase))
                smoke = true;
            else if (page is null && arg.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                page = arg[prefix.Length..].ToLowerInvariant() switch
                {
                    "network" => 0, "ping" => 1, "trace" => 2, "ports" => 3, "diagnostics" => 4,
                    _ => InvalidPage
                };
            else return InvalidPage;
        }
        return smoke ? page ?? 0 : InvalidPage;
    }

    public static (IReadOnlyList<AdapterService>, DefaultExit, int) Network()
    {
        var current = new IPv4Configuration("DHCP", "192.0.2.12", "255.255.255.0", "192.0.2.1", ["192.0.2.53"]);
        AdapterService[] adapters =
        [
            new("wired", 1, 1, "示例以太网", "演示用有线接口", "", true, true,
                IPv4Configuration.Dhcp, current, false, true, null, true, true),
            new("wifi", 2, 2, "示例无线网络", "演示用无线接口", "", true, true,
                IPv4Configuration.Dhcp, IPv4Configuration.Empty, true, false, null, false, true)
        ];
        return (adapters, new DefaultExit(DefaultExitKind.Interface, adapters[0].Name, 1, 1,
            false, false, current.Gateway), 0);
    }

    public static PingTopSnapshot Ping()
    {
        var items = new List<PingHostItem>();
        for (int i = 1; i <= 30; i++)
        {
            var target = $"198.51.100.{i}";
            var stats = new RollingStatsAccumulator();
            for (int j = 0; j < 36; j++)
            {
                bool lost = i % 7 == 0 || (i % 4 == 0 && j % 6 == 0);
                stats.Record(lost ? null : 5 + i * 0.3 + Math.Sin(j * 0.7) + j % 5,
                    DateTimeOffset.UnixEpoch.AddSeconds(j));
            }
            var sample = stats.Snapshot();
            var state = HostMonitorStateExtensions.Classify(sample, false, false, null, null);
            items.Add(new(target, i, target, target, null, null, false, false, state, sample,
                null, null, null, null, null, null, null, null, null));
        }
        return new(false, false, false, 1, 120, null, null, "合成样本 · 可筛选和翻页，未发送数据包。",
            [], items, [], items.Count, items.Count(PingHandoverBuilder.IsOnline),
            items.Count(item => item.State.IsAbnormal()), 0, 0);
    }

    public static MtrStateSnapshot Trace() => new(false, "演示", "203.0.113.8", "203.0.113.8",
        null, null, null, "演示", 5, 5, false,
        [
            new(1, "192.0.2.1", null, null, false, 1, 5, 5, 0, 1, 1, 1, 1, 0),
            new(2, "198.51.100.1", null, null, false, 4, 5, 5, 0, 4, 4, 4, 4, 0),
            new(3, "203.0.113.8", null, null, true, 9, 5, 5, 0, 9, 9, 9, 9, 0)
        ], null, null, false, null, null, "", false);
}

// 此文件也由测试项目直接编译，以下界面规则不依赖窗口或探测服务。
internal enum PingRunAction { RefreshOnly, Start, TogglePause }

internal static class UiBoundary
{
    internal static PingRunAction DecidePingAction(PingTopSnapshot? displayed, PingTopSnapshot current)
    {
        // 引擎可能在下一次界面刷新前中止，不能把旧按钮上的暂停或恢复解释为开始。
        if (displayed is null || displayed.Monitoring != current.Monitoring ||
            displayed.GloballyPaused != current.GloballyPaused)
            return PingRunAction.RefreshOnly;
        return displayed.Monitoring ? PingRunAction.TogglePause : PingRunAction.Start;
    }

    // 停止事件只能作用于按钮所属的那次追踪。引擎可能先于定时刷新结束。
    internal static bool CanStopTrace(object sender, object? activeButton, MtrStateSnapshot? displayed, bool running) =>
        ReferenceEquals(sender, activeButton) && displayed is { Running: true } && running;

    internal static bool MatchesTraceTarget(MtrStateSnapshot snap, string current, string submitted)
    {
        // 输入无效或解析失败时，引擎会清空快照中的目标。仅用提交值判断旧错误是否仍适用。
        if (snap.Hops.Count == 0 && snap.ErrorMessage != null) return current.Trim() == submitted;
        return string.Equals(TargetValidator.ValidateHostOrIP(current).Normalized,
            snap.TargetInput, StringComparison.OrdinalIgnoreCase);
    }

    internal static (string? Hosts, string? Error) PrepareTargets(
        string draft, bool monitoring, IEnumerable<string> current)
    {
        if (monitoring) return (null, "请先停止监控，再添加目标。");
        const int limit = TargetValidator.MaxExpandedTargets;
        if (draft.Length > limit * 256) return (null, "输入过长，整批未添加。");

        // 仅将逐项校验过的主机重新拼成列表，原始输入不交给支持网段展开的解析器。
        var seen = new HashSet<string>(current, StringComparer.OrdinalIgnoreCase);
        var hosts = new List<string>();
        var input = draft.AsSpan();
        foreach (var range in input.SplitAny(" \t\r\n"))
        {
            var token = input[range];
            if (token.IsEmpty) continue;
            if (seen.Count >= limit) return (null, $"目标总数不能超过 {limit}，整批未添加。");
            var host = token.Length <= 254 ? TargetValidator.ValidateHostOrIP(token.ToString()).Normalized : null;
            if (host is null || !token.SequenceEqual(host.AsSpan()) ||
                (hosts.Count > 0 && host.Equals("to", StringComparison.OrdinalIgnoreCase) &&
                    !input[range.End..].Trim().IsEmpty))
                return (null, $"第 {hosts.Count + 1} 项无效。仅支持单个 IPv4 或域名，整批未添加。");
            if (!seen.Add(host)) return (null, $"第 {hosts.Count + 1} 项与已有目标或本批输入重复，整批未添加。");
            hosts.Add(host);
        }
        if (hosts.Count == 0) return (null, "请先输入目标。");
        return (string.Join("\n", hosts), null);
    }

    internal static bool HasPingResults(IEnumerable<PingHostItem> items) =>
        items.Any(item => item.Stats.Sent > 0 || item.LocalFailures > 0 ||
            item.ResolveError != null || item.ProbeFailure != null);

    internal static string QuickPingText(PingTopSnapshot snapshot)
    {
        if (snapshot.GloballyPaused) return $"批量 Ping · 已暂停，{snapshot.TotalCount} 个目标";
        if (snapshot.Monitoring) return $"批量 Ping    {snapshot.OnlineCount} / {snapshot.TotalCount} 在线";
        if (!HasPingResults(snapshot.Items)) return $"批量 Ping · {snapshot.TotalCount} 个目标，暂无结果";
        return $"批量 Ping · 已停止\n历史在线 {snapshot.OnlineCount} / {snapshot.TotalCount}";
    }

    internal static bool LinkUp(AdapterService nic) =>
        nic.DevicePresent && nic.CanConfigure && nic.LinkActive == true;

    internal static (string Label, IPv4Configuration? Address) NetworkState(AdapterService? nic)
    {
        if (nic == null || !nic.DevicePresent || !nic.CanConfigure || nic.LinkActive is null) return ("状态未知", null);
        if (nic.LinkActive == false) return ("链路已断开", null);
        if (nic.RunningIPv4 is { } address) return ("IPv4 可用", address);
        if (nic.Config.IsDhcp && nic.Current.IsDhcp) return ("等待 DHCP 地址", null);
        return ("地址状态未知", null);
    }
}

// 独立于演示入口，便于对实际发布步骤做合成文件冲突测试。
internal static class NewReport
{
    private const uint GenericWrite = 0x40000000;
    private const uint DeleteAccess = 0x00010000;
    private enum FileInfoClass { FileRenameInfo = 3, FileDispositionInfo = 4 }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string name, uint access, FileShare share,
        nint security, FileMode creation, FileOptions flags, nint template);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern bool SetFileInformationByHandle(SafeFileHandle handle, FileInfoClass infoClass,
        byte[] information, int size);

    internal static string Destination(string directory, string stem, string format)
    {
        if (!Path.IsPathFullyQualified(directory) || format is not ("csv" or "md" or "json" or "txt"))
            throw new IOException("请选择有效的报告目录和格式。");
        if (string.IsNullOrWhiteSpace(stem) || stem != stem.Trim() || stem.EndsWith('.') ||
            stem.Length + format.Length + 1 > 255 || stem.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 ||
            stem.IndexOfAny(['/', '\\', ':']) >= 0)
            throw new IOException("请输入有效的文件名，不要包含路径或首尾空格。");
        var device = stem.Split('.')[0].TrimEnd().ToUpperInvariant();
        if (device is "CON" or "PRN" or "AUX" or "NUL" or "CONIN$" or "CONOUT$" ||
            (device.Length == 4 && (device[..3] is "COM" or "LPT") && "0123456789¹²³".Contains(device[3])))
            throw new IOException("文件名为系统保留名称，请换名。");
        return Path.Combine(directory, $"{stem}.{format}");
    }

    internal static async Task<bool> WriteAsync(string path, string content, bool bom,
        Func<bool> stillCurrent, CancellationToken token)
    {
        const string conflict = "已有同名文件或目录，请换名保存。";
        var directory = Path.GetDirectoryName(path);
        if (string.IsNullOrEmpty(directory) || !Path.IsPathFullyQualified(path) || path.Contains('\0'))
            throw new IOException("请选择有效的报告保存路径。");
        token.ThrowIfCancellationRequested();
        if (Path.Exists(path)) throw new IOException(conflict);
        var temporary = Path.Combine(directory, Path.GetRandomFileName() + ".tmp");
        // 创建时即取得重命名和清理权限，直到发布或标记删除都不共享、不重开临时路径。
        using var handle = CreateFileW(Win32Path.ForNativeFile(temporary), GenericWrite | DeleteAccess, FileShare.None,
            0, FileMode.CreateNew, FileOptions.Asynchronous, 0);
        if (handle.IsInvalid)
            throw new IOException("无法创建报告临时文件。", new Win32Exception(Marshal.GetLastPInvokeError()));
        FileStream? stream = null;
        bool published = false;
        try
        {
            stream = new FileStream(handle, FileAccess.Write, 4096, isAsync: true);
            await using (var writer = new StreamWriter(stream, new UTF8Encoding(bom), leaveOpen: true))
            {
                await writer.WriteAsync(content.AsMemory(), token);
                await writer.FlushAsync(token);
            }
            await Task.Run(() => stream.Flush(flushToDisk: true), token);

            if (!stillCurrent()) return false;
            var rename = RenameInformation(Win32Path.ForNativeFile(path));
            token.ThrowIfCancellationRequested();
            if (!SetFileInformationByHandle(handle, FileInfoClass.FileRenameInfo, rename, rename.Length))
            {
                var error = new Win32Exception(Marshal.GetLastPInvokeError());
                throw new IOException(error.NativeErrorCode is 80 or 183 || Path.Exists(path)
                    ? conflict : "无法发布报告。", error);
            }
            published = true;
            return true;
        }
        finally
        {
            // FileStream 也会关闭句柄，必须先在原句柄上设置 FILE_DISPOSITION_INFO。
            using (stream)
            {
                if (!published && !SetFileInformationByHandle(handle, FileInfoClass.FileDispositionInfo,
                    BitConverter.GetBytes(1), sizeof(int)))
                    throw new IOException("无法清理报告临时文件。", new Win32Exception(Marshal.GetLastPInvokeError()));
            }
        }
    }

    private static byte[] RenameInformation(string path)
    {
        // FILE_RENAME_INFO 前两项按指针对齐。全零表示禁止覆盖，使用绝对路径。
        int lengthOffset = 2 * IntPtr.Size;
        int nameOffset = lengthOffset + sizeof(uint);
        int nameBytes = checked(path.Length * sizeof(char));
        var info = new byte[nameOffset + nameBytes + sizeof(char)];
        BitConverter.TryWriteBytes(info.AsSpan(lengthOffset), nameBytes);
        MemoryMarshal.AsBytes(path.AsSpan()).CopyTo(info.AsSpan(nameOffset));
        return info;
    }
}
