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
        if (string.IsNullOrEmpty(text) || text.Length > 15) return false;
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
    public const int MaxExpandedTargets = 16384;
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

        // 仅允许一个末尾根标签，拒绝被系统解析为非标准数字地址的主机名。
        var trimmed = s.EndsWith('.') ? s[..^1] : s;
        if (trimmed.Length == 0 || trimmed.Length > 253)
            return (null, "主机名长度超出 RFC 1123 限制（1-253 字符）。");

        if (IPAddress.TryParse(trimmed, out _))
            return (null, "IPv4 地址必须使用标准点分十进制格式。");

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

        // 保留绝对域名的根点，避免解析时附加本机 DNS 搜索后缀。
        return (s, null);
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
    // 每个绝对域名最多 254 字符，另留 CRLF。允许一倍的重复输入余量。
    internal const int MaxInputChars = TargetValidator.MaxExpandedTargets * 256;
    internal const int MaxTokens = TargetValidator.MaxExpandedTargets * 2;
    internal const int MaxCidrHosts = TargetValidator.MaxExpandedTargets * 2;

    public static (IReadOnlyList<string>? Hosts, int PrefixBits, string? Error) ParseCIDR(string raw)
    {
        var (first, count, bits, error) = ParseRange(raw);
        if (error is not null) return (null, bits, error);

        var hosts = new List<string>(count);
        for (int i = 0; i < count; i++)
            hosts.Add(IPv4Math.FormatIPv4(first + (uint)i));
        return (hosts, bits, null);
    }

    private static (uint First, int Count, int PrefixBits, string? Error) ParseRange(string raw)
    {
        if (string.IsNullOrWhiteSpace(raw) || raw.IndexOf('\0') >= 0)
            return (0, 0, 0, "无效的 CIDR 表达式。");

        var s = raw.Trim();
        if (s.StartsWith('-'))
            return (0, 0, 0, "CIDR 不能以 '-' 开头。");

        var slash = s.IndexOf('/');
        if (slash <= 0 || slash != s.LastIndexOf('/'))
            return (0, 0, 0, $"CIDR 格式错误：{s}");

        var ipStr = s[..slash];
        var bitsStr = s[(slash + 1)..];
        if (!IPv4Math.TryParseIPv4(ipStr, out var ip))
            return (0, 0, 0, $"CIDR 地址无效：{s}");

        if (!int.TryParse(bitsStr, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out int bits))
            return (0, 0, 0, $"CIDR 前缀无效：{s}");

        if (bits < TargetValidator.MinCidrPrefixLength || bits > 32)
            return (0, 0, bits, $"CIDR 规模受限：仅允许 /{TargetValidator.MinCidrPrefixLength} 至 /32（拒绝 /{bits}）。");

        uint mask = IPv4Math.PrefixLengthToMask(bits);
        uint network = ip & mask;
        if (network == 0)
            return (0, 0, bits, $"拒绝 0.0.0.0/{bits} 网段。");

        int size = 1 << (32 - bits);
        return bits >= 31 ? (network, size, bits, null) : (network + 1u, size - 2, bits, null);
    }

    public static TargetListParseResult ParseTargetList(
        string? raw,
        int maxTargets = TargetValidator.MaxExpandedTargets,
        ISet<string>? existingLowercase = null)
    {
        maxTargets = Math.Clamp(maxTargets, 0, TargetValidator.MaxExpandedTargets);
        var targets = new List<string>();
        var rejected = new List<RejectedTargetInput>();
        var cidrBits = new List<int>();
        int duplicateCount = 0;

        TargetListParseResult Stop(string reason, int truncated = 0)
        {
            rejected.Add(new RejectedTargetInput("<输入>", reason));
            return new(targets, rejected, duplicateCount, truncated, cidrBits);
        }

        if (string.IsNullOrEmpty(raw)) return new(targets, rejected, 0, 0, cidrBits);
        if (raw.Length > MaxInputChars)
            return Stop($"输入超过 {MaxInputChars:N0} 个字符，整段未处理。");
        if (raw.IndexOf('\0') >= 0)
            return Stop("输入包含非法 NUL 字节。");

        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        if (existingLowercase is not null)
        {
            foreach (var ex in existingLowercase)
            {
                if (seen.Count >= maxTargets) break;
                seen.Add(ex);
            }
        }

        void Add(string host)
        {
            if (seen.Add(host)) targets.Add(host);
            else duplicateCount++;
        }

        int tokens = 0;
        int remaining = MaxCidrHosts;
        var expanded = new HashSet<(uint First, int Count)>();
        var input = raw.AsSpan();
        foreach (var lineRange in input.SplitAny("\r\n"))
        {
            var line = input[lineRange].Trim();
            if (line.IsEmpty || line[0] == '#') continue;

            foreach (var range in line.SplitAny(" \t,;，；"))
            {
                if (line[range].IsEmpty) continue;
                if (++tokens > MaxTokens)
                    return Stop($"输入超过 {MaxTokens:N0} 个标记，剩余输入未处理。");
                if (remaining == 0)
                    return Stop($"已达到累计展开上限 {MaxCidrHosts:N0} 个地址，剩余输入未处理。");

                // 截断数只计当前标记可确定的地址数，不为统计后续输入继续遍历。
                var token = line[range].ToString();
                if (!token.Contains('/'))
                {
                    var (norm, err) = TargetValidator.ValidateHostOrIP(token);
                    if (seen.Count >= maxTargets)
                        return Stop($"已达到列表上限 {maxTargets:N0} 个目标，剩余输入未处理。", norm is null ? 0 : 1);
                    if (norm is null) rejected.Add(new(token, err ?? "无效目标"));
                    else Add(norm);
                    continue;
                }

                var (first, count, bits, error) = ParseRange(token);
                if (seen.Count >= maxTargets)
                    return Stop($"已达到列表上限 {maxTargets:N0} 个目标，剩余输入未处理。", count);
                if (error is not null)
                {
                    rejected.Add(new(token, error));
                    continue;
                }

                // 按去重前的地址数计费，完整处理过的网段不再生成字符串。
                if (count > remaining)
                    return Stop($"累计展开将超过 {MaxCidrHosts:N0} 个地址，本段及剩余输入未处理。", count);
                remaining -= count;
                cidrBits.Add(bits);
                if (!expanded.Add((first, count)))
                {
                    duplicateCount += count;
                    continue;
                }

                for (int i = 0; i < count; i++)
                {
                    if (seen.Count >= maxTargets)
                        return Stop($"已达到列表上限 {maxTargets:N0} 个目标，本段余下 {count - i} 个地址及后续输入未处理。", count - i);
                    Add(IPv4Math.FormatIPv4(first + (uint)i));
                }
            }
        }

        return new(targets, rejected, duplicateCount, 0, cidrBits);
    }
}
