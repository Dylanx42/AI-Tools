using System.Net;
using System.Net.Sockets;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.Core.Validation;

public static class IPv4Math
{
    /// <summary>
    /// Strict dotted-decimal IPv4 parser (rejects octal/hex/short forms and leading zeros like 010.0.0.1).
    /// Returns host-order uint32.
    /// </summary>
    public static bool TryParseIPv4(string? text, out uint address)
    {
        address = 0;
        if (string.IsNullOrEmpty(text)) return false;
        if (text.IndexOf('\0') >= 0) return false;

        var parts = text.Split('.');
        if (parts.Length != 4) return false;

        uint result = 0;
        for (int i = 0; i < 4; i++)
        {
            var part = parts[i];
            if (part.Length == 0 || part.Length > 3) return false;
            if (part.Length > 1 && part[0] == '0') return false;
            int val = 0;
            for (int j = 0; j < part.Length; j++)
            {
                char c = part[j];
                if (c < '0' || c > '9') return false;
                val = val * 10 + (c - '0');
            }
            if (val > 255) return false;
            result = (result << 8) | (uint)val;
        }

        address = result;
        return true;
    }

    public static string FormatIPv4(uint address) =>
        $"{(address >> 24) & 0xFF}.{(address >> 16) & 0xFF}.{(address >> 8) & 0xFF}.{address & 0xFF}";

    public static uint ToNetworkOrder(uint hostOrder) =>
        (uint)IPAddress.HostToNetworkOrder(unchecked((int)hostOrder));

    public static uint FromNetworkOrder(uint networkOrder) =>
        unchecked((uint)IPAddress.NetworkToHostOrder(unchecked((int)networkOrder)));

    public static IPAddress ToIPAddress(uint hostOrder) =>
        new([
            (byte)((hostOrder >> 24) & 0xFF),
            (byte)((hostOrder >> 16) & 0xFF),
            (byte)((hostOrder >> 8) & 0xFF),
            (byte)(hostOrder & 0xFF)
        ]);

    public static bool TryFromIPAddress(IPAddress? ip, out uint hostOrder)
    {
        hostOrder = 0;
        if (ip is null || ip.AddressFamily != AddressFamily.InterNetwork) return false;
        Span<byte> bytes = stackalloc byte[4];
        if (!ip.TryWriteBytes(bytes, out int written) || written != 4) return false;
        hostOrder = ((uint)bytes[0] << 24) | ((uint)bytes[1] << 16) | ((uint)bytes[2] << 8) | bytes[3];
        return true;
    }

    public static uint PrefixLengthToMask(int bits) =>
        bits <= 0 ? 0u : bits >= 32 ? 0xFFFFFFFFu : ~((1u << (32 - bits)) - 1u);

    public static bool IsValidSubnetMask(string? maskText, out uint mask)
    {
        mask = 0;
        if (!TryParseIPv4(maskText, out var m) || m == 0) return false;
        uint inv = ~m;
        if (((inv + 1u) & inv) != 0) return false;
        mask = m;
        return true;
    }

    public static int MaskToPrefixLength(uint mask)
    {
        int count = 0;
        uint v = mask;
        while ((v & 0x80000000u) != 0)
        {
            count++;
            v <<= 1;
        }
        return count;
    }

    public static string? Subnet24Cidr(string? ipText)
    {
        if (!TryParseIPv4(ipText, out var ip)) return null;
        return $"{FormatIPv4(ip & 0xFFFFFF00u)}/24";
    }
}

public static class IPv4Scope
{
    public static string Classify(string? ipText)
    {
        if (!IPv4Math.TryParseIPv4(ipText, out var ip)) return "未知";
        return Classify(ip);
    }

    public static string Classify(uint ip)
    {
        if (In(ip, 0x0A000000u, 8)) return "私网 RFC1918";
        if (In(ip, 0xAC100000u, 12)) return "私网 RFC1918";
        if (In(ip, 0xC0A80000u, 16)) return "私网 RFC1918";
        if (In(ip, 0x64400000u, 10)) return "共享地址 CGNAT";
        if (In(ip, 0xA9FE0000u, 16)) return "链路本地";
        if (In(ip, 0x7F000000u, 8)) return "环回";
        if (In(ip, 0xC6120000u, 15)) return "基准测试";
        if (In(ip, 0xC0000200u, 24) || In(ip, 0xC6336400u, 24) || In(ip, 0xCB007100u, 24)) return "文档示例";
        if (ip == 0xC0000009u || ip == 0xC000000Au) return "公网";
        if (In(ip, 0xC0000000u, 24)) return "协议保留";
        if (In(ip, 0xC0586300u, 24)) return "6to4 中继";
        if (In(ip, 0xE0000000u, 4)) return "组播";
        if (ip == 0xFFFFFFFFu) return "广播";
        if (In(ip, 0xF0000000u, 4)) return "保留";
        if (In(ip, 0x00000000u, 8)) return "本网络保留";
        return "公网";
    }

    private static bool In(uint ip, uint net, int bits)
    {
        uint mask = IPv4Math.PrefixLengthToMask(bits);
        return (ip & mask) == (net & mask);
    }
}

public static class TargetValidator
{
    public const int MaxPorts = 1024;
    public const int MaxExpandedTargets = 16384;
    public const int MaxTotalPortProbes = 65536;
    public const int MinCidrPrefixLength = 22;

    public static (string? Normalized, string? Error) ValidateHostOrIP(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return (null, "目标不能为空。");
        if (raw.IndexOf('\0') >= 0)
            return (null, "目标包含非法控制字符。");

        var s = raw.Trim();
        if (s.StartsWith('-'))
            return (null, "目标不能以 '-' 开头（安全防注入拦截）。");

        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                      (c >= '0' && c <= '9') || c == '.' || c == '-';
            if (!ok)
                return (null, $"目标包含非法字符 '{c}'。");
        }

        if (IPv4Math.TryParseIPv4(s, out var ipv4))
        {
            if (ipv4 == 0)
                return (null, "拒绝无效目标 0.0.0.0。");
            return (s, null);
        }

        // Reject malformed dotted-numeric strings like 1.2.3.999 or 10.0.0
        var trimmed = s.TrimEnd('.');
        if (trimmed.Length == 0 || trimmed.Length > 253)
            return (null, "主机名长度超出 RFC 1123 限制（1-253 字符）。");

        var labels = trimmed.Split('.');
        for (int i = 0; i < labels.Length; i++)
        {
            var label = labels[i];
            if (label.Length == 0 || label.Length > 63)
                return (null, $"主机名标签无效：{s}");
            if (label[0] == '-' || label[^1] == '-')
                return (null, $"主机名标签不能以 '-' 开头或结尾：{s}");
        }

        var lastLabel = labels[^1];
        bool hasAsciiLetter = false;
        for (int i = 0; i < lastLabel.Length; i++)
        {
            char c = lastLabel[i];
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'))
            {
                hasAsciiLetter = true;
                break;
            }
        }
        if (!hasAsciiLetter)
            return (null, $"无效的 IPv4 或主机名：{s}");

        return (trimmed, null);
    }

    public static (IReadOnlyList<int>? Ports, string? Error) ExpandPorts(string? raw, int maxPorts = MaxPorts)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return (null, "端口列表不能为空。");
        if (raw.IndexOf('\0') >= 0)
            return (null, "端口列表包含非法字符。");

        var s = raw.Trim();
        if (s.StartsWith('-'))
            return (null, "端口参数不能以 '-' 开头。");

        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (!((c >= '0' && c <= '9') || c == ',' || c == '-' || c == ' '))
                return (null, $"端口参数包含非法字符 '{c}'。");
        }

        var set = new SortedSet<int>();
        int preDedupCount = 0;
        var tokens = s.Split(',', StringSplitOptions.TrimEntries);
        foreach (var token in tokens)
        {
            if (string.IsNullOrEmpty(token))
                return (null, "端口列表中存在空项。");

            var dashIdx = token.IndexOf('-');
            if (dashIdx < 0)
            {
                if (!int.TryParse(token, out int port) || port < 1 || port > 65535)
                    return (null, $"端口越界或无效：{token}（有效范围 1–65535）。");
                preDedupCount++;
                if (preDedupCount > maxPorts)
                    return (null, $"端口展开总数超过上限 {maxPorts}。");
                set.Add(port);
            }
            else
            {
                if (token.IndexOf('-', dashIdx + 1) >= 0)
                    return (null, $"端口范围格式错误：{token}");
                var startStr = token[..dashIdx];
                var endStr = token[(dashIdx + 1)..];
                if (!int.TryParse(startStr, out int start) || !int.TryParse(endStr, out int end) ||
                    start < 1 || end > 65535 || start > end)
                    return (null, $"端口范围无效：{token}（应为 1–65535 且起始不大于结束）。");

                int span = end - start + 1;
                preDedupCount += span;
                if (preDedupCount > maxPorts)
                    return (null, $"端口展开总数超过上限 {maxPorts}。");
                for (int p = start; p <= end; p++) set.Add(p);
            }
        }

        if (set.Count == 0)
            return (null, "至少需要一个有效端口。");

        return (set.ToList(), null);
    }

    public static string FormatPortSpec(IReadOnlyList<int> sortedPorts)
    {
        if (sortedPorts.Count == 0) return "";
        var parts = new List<string>();
        int start = sortedPorts[0];
        int prev = start;
        for (int i = 1; i < sortedPorts.Count; i++)
        {
            int cur = sortedPorts[i];
            if (cur == prev + 1)
            {
                prev = cur;
            }
            else
            {
                parts.Add(start == prev ? start.ToString() : $"{start}-{prev}");
                start = prev = cur;
            }
        }
        parts.Add(start == prev ? start.ToString() : $"{start}-{prev}");
        return string.Join(",", parts);
    }

    public static async Task<(string? IP, string? Error)> ResolveIPv4Async(string target, CancellationToken ct = default)
    {
        var (norm, err) = ValidateHostOrIP(target);
        if (norm is null) return (null, err);
        if (IPv4Math.TryParseIPv4(norm, out _)) return (norm, null);

        try
        {
            var addrs = await Dns.GetHostAddressesAsync(norm, AddressFamily.InterNetwork, ct);
            foreach (var addr in addrs)
            {
                if (IPv4Math.TryFromIPAddress(addr, out var v) && v != 0)
                    return (IPv4Math.FormatIPv4(v), null);
            }
            return (null, $"域名 {norm} 未解析到有效 IPv4 地址。");
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex)
        {
            return (null, $"DNS 解析失败：{ex.Message}");
        }
    }
}

public sealed record TargetListParseResult(
    IReadOnlyList<string> Targets,
    IReadOnlyList<RejectedTargetInput> Rejected,
    int DuplicateCount,
    int TruncatedCount,
    IReadOnlyList<int> CidrPrefixLengths);

public static class CIDRExpander
{
    public static (IReadOnlyList<string>? Hosts, int PrefixBits, string? Error) ParseCIDR(string raw)
    {
        if (string.IsNullOrWhiteSpace(raw) || raw.IndexOf('\0') >= 0)
            return (null, 0, "无效的 CIDR 表达式。");

        var s = raw.Trim();
        if (s.StartsWith('-'))
            return (null, 0, "CIDR 不能以 '-' 开头。");

        var slash = s.IndexOf('/');
        if (slash <= 0 || slash != s.LastIndexOf('/'))
            return (null, 0, $"CIDR 格式错误：{s}");

        var ipStr = s[..slash];
        var bitsStr = s[(slash + 1)..];
        if (!IPv4Math.TryParseIPv4(ipStr, out var ip))
            return (null, 0, $"CIDR 地址无效：{s}");

        if (!int.TryParse(bitsStr, out int bits) || bitsStr.StartsWith('+') || bitsStr.StartsWith('-'))
            return (null, 0, $"CIDR 前缀无效：{s}");

        if (bits < TargetValidator.MinCidrPrefixLength || bits > 32)
            return (null, bits, $"CIDR 规模受限：仅允许 /{TargetValidator.MinCidrPrefixLength} 至 /32（拒绝 /{bits}）。");

        uint mask = IPv4Math.PrefixLengthToMask(bits);
        uint network = ip & mask;
        if (network == 0)
            return (null, bits, $"拒绝 0.0.0.0/{bits} 网段。");

        var hosts = new List<string>();
        if (bits == 32)
        {
            hosts.Add(IPv4Math.FormatIPv4(network));
        }
        else if (bits == 31)
        {
            hosts.Add(IPv4Math.FormatIPv4(network));
            hosts.Add(IPv4Math.FormatIPv4(network + 1u));
        }
        else
        {
            uint broadcast = network | ~mask;
            for (uint cur = network + 1u; cur < broadcast; cur++)
            {
                hosts.Add(IPv4Math.FormatIPv4(cur));
            }
        }

        return (hosts, bits, null);
    }

    public static TargetListParseResult ParseTargetList(
        string? raw,
        int maxTargets = TargetValidator.MaxExpandedTargets,
        ISet<string>? existingLowercase = null)
    {
        var targets = new List<string>();
        var rejected = new List<RejectedTargetInput>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (existingLowercase is not null)
        {
            foreach (var ex in existingLowercase) seen.Add(ex);
        }

        int duplicateCount = 0;
        int truncatedCount = 0;
        var cidrBits = new List<int>();

        if (string.IsNullOrEmpty(raw))
            return new TargetListParseResult(targets, rejected, 0, 0, cidrBits);

        if (raw.IndexOf('\0') >= 0)
        {
            rejected.Add(new RejectedTargetInput("<输入>", "输入包含非法 NUL 字节。"));
            return new TargetListParseResult(targets, rejected, 0, 0, cidrBits);
        }

        var lines = raw.Replace("\r\n", "\n").Replace('\r', '\n').Split('\n');
        foreach (var rawLine in lines)
        {
            var trimmedLine = rawLine.Trim();
            if (string.IsNullOrEmpty(trimmedLine) || trimmedLine.StartsWith('#'))
                continue;

            var tokens = trimmedLine.Split([' ', '\t', ',', ';', '，', '；'], StringSplitOptions.RemoveEmptyEntries);
            foreach (var token in tokens)
            {
                if (token.Contains('/'))
                {
                    var (hosts, bits, err) = ParseCIDR(token);
                    if (hosts is null)
                    {
                        rejected.Add(new RejectedTargetInput(token, err ?? "CIDR 无效"));
                        continue;
                    }
                    cidrBits.Add(bits);
                    foreach (var h in hosts)
                    {
                        if (!seen.Add(h))
                        {
                            duplicateCount++;
                            continue;
                        }
                        if (seen.Count > maxTargets)
                        {
                            seen.Remove(h);
                            truncatedCount++;
                            continue;
                        }
                        targets.Add(h);
                    }
                }
                else
                {
                    var (norm, err) = TargetValidator.ValidateHostOrIP(token);
                    if (norm is null)
                    {
                        rejected.Add(new RejectedTargetInput(token, err ?? "无效目标"));
                        continue;
                    }
                    if (!seen.Add(norm))
                    {
                        duplicateCount++;
                        continue;
                    }
                    if (seen.Count > maxTargets)
                    {
                        seen.Remove(norm);
                        truncatedCount++;
                        continue;
                    }
                    targets.Add(norm);
                }
            }
        }

        if (truncatedCount > 0)
        {
            rejected.Add(new RejectedTargetInput($"共 {truncatedCount} 项", $"超出列表上限 {maxTargets:N0} 个目标。"));
        }

        return new TargetListParseResult(targets, rejected, duplicateCount, truncatedCount, cidrBits);
    }
}

public static class ToolLocator
{
    public static string? Locate(string exeName)
    {
        if (string.IsNullOrWhiteSpace(exeName) || exeName.Length > 64) return null;
        if (exeName[0] == '-' || exeName[0] == '.') return null;
        foreach (char c in exeName)
        {
            bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                      (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-';
            if (!ok) return null;
        }

        var system32 = Environment.GetFolderPath(Environment.SpecialFolder.System);
        var programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        var programFilesX86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
        var appToolsDir = Path.Combine(AppContext.BaseDirectory, "tools");

        string[] searchDirs =
        [
            system32,
            Path.Combine(programFiles, "Nmap"),
            Path.Combine(programFilesX86, "Nmap"),
            appToolsDir
        ];

        foreach (var dir in searchDirs)
        {
            if (string.IsNullOrWhiteSpace(dir)) continue;
            var candidate = Path.Combine(dir, exeName);
            try
            {
                if (File.Exists(candidate))
                {
                    var attrs = File.GetAttributes(candidate);
                    if ((attrs & FileAttributes.Directory) == 0)
                        return Path.GetFullPath(candidate);
                }
            }
            catch
            {
                // Ignore inaccessible dirs
            }
        }

        return null;
    }

    public static ToolInventory ProbeInventory() => new(
        TracertPath: Locate("tracert.exe"),
        NmapPath: Locate("nmap.exe"),
        NetshPath: Locate("netsh.exe"),
        RoutePath: Locate("route.exe"));
}
