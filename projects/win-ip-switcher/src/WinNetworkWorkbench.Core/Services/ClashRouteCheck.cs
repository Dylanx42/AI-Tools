using System.IO.Pipes;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.Core.Services;

/// <summary>
/// Windows adaptation of ClashRouteCheck:
/// Opens a live TLS connection to domain:443, keeps it open, and queries Clash Verge / Mihomo
/// via Windows Named Pipe (\\.\pipe\verge-mihomo) or local HTTP controller fallback,
/// strictly correlating on (tcp, sourceIP, sourcePort, host, 443).
/// </summary>
public static class ClashRouteChecker
{
    private const int MaxResponseBytes = 2 * 1024 * 1024;
    private const int MaxHeaderBytes = 16 * 1024;

    public static async Task<ClashRouteEvidence> CheckDomainAsync(string rawDomain, CancellationToken ct = default)
    {
        var trimmed = (rawDomain ?? "").Trim().TrimEnd('.');
        var (norm, err) = TargetValidator.ValidateHostOrIP(trimmed);
        if (norm is null)
            throw new InvalidOperationException(err ?? "域名格式无效。");
        if (IPv4Math.TryParseIPv4(norm, out _))
            throw new InvalidOperationException("Clash 分流核对仅支持域名，不支持纯 IPv4 地址。");

        using var tlsCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        tlsCts.CancelAfter(TimeSpan.FromSeconds(8));

        using var tcp = new TcpClient();
        try
        {
            await tcp.ConnectAsync(norm, 443, tlsCts.Token);
        }
        catch (Exception ex)
        {
            throw new InvalidOperationException($"无法连接 {norm}:443（{ex.Message}）。");
        }

        using var ssl = new SslStream(tcp.GetStream(), leaveInnerStreamOpen: false);
        try
        {
            await ssl.AuthenticateAsClientAsync(new SslClientAuthenticationOptions
            {
                TargetHost = norm
            }, tlsCts.Token);
        }
        catch (Exception ex)
        {
            throw new InvalidOperationException($"TLS 握手失败（{norm}:443）：{ex.Message}");
        }

        if (tcp.Client.LocalEndPoint is not IPEndPoint localEp)
            throw new InvalidOperationException("无法读取本机临时源地址与端口。");

        string sourceIp = localEp.Address.IsIPv4MappedToIPv6
            ? localEp.Address.MapToIPv4().ToString()
            : localEp.Address.ToString();
        int sourcePort = localEp.Port;

        // Keep TLS connection open while querying Clash /connections
        var (jsonBody, endpointLabel) = await QueryClashConnectionsAsync(ct);
        return CorrelateConnections(norm, sourceIp, sourcePort, jsonBody, endpointLabel);
    }

    public static ClashRouteEvidence CorrelateConnections(
        string domain,
        string sourceIP,
        int sourcePort,
        string connectionsJson,
        string controlEndpoint)
    {
        using var doc = JsonDocument.Parse(connectionsJson);
        if (!doc.RootElement.TryGetProperty("connections", out var arr) || arr.ValueKind != JsonValueKind.Array)
            throw new InvalidOperationException("Clash 控制接口返回的 /connections 缺少 connections 数组。");

        var matches = new List<JsonElement>();
        foreach (var item in arr.EnumerateArray())
        {
            if (!item.TryGetProperty("metadata", out var meta) || meta.ValueKind != JsonValueKind.Object)
                continue;

            var net = GetString(meta, "network");
            if (!string.Equals(net, "tcp", StringComparison.OrdinalIgnoreCase)) continue;

            var sIp = GetString(meta, "sourceIP");
            var sPortStr = GetStringOrNumber(meta, "sourcePort");
            var dPortStr = GetStringOrNumber(meta, "destinationPort");
            var host = GetString(meta, "host").TrimEnd('.');

            if (!string.Equals(sIp, sourceIP, StringComparison.OrdinalIgnoreCase)) continue;
            if (!int.TryParse(sPortStr, out int sp) || sp != sourcePort) continue;
            if (!int.TryParse(dPortStr, out int dp) || dp != 443) continue;
            if (!string.Equals(host, domain, StringComparison.OrdinalIgnoreCase)) continue;

            matches.Add(item);
        }

        if (matches.Count == 0)
            throw new InvalidOperationException(
                $"在 Clash 活跃连接中未找到 {sourceIP}:{sourcePort} -> {domain}:443，可能该流量未经过 Clash 代理或已直连绕过。");
        if (matches.Count > 1)
            throw new InvalidOperationException("有多条连接符合条件，无法确认实际链路。");

        var hit = matches[0];
        var rule = SanitizeDisplay(GetString(hit, "rule"));
        var payload = SanitizeDisplay(GetString(hit, "rulePayload"));

        var rawChains = new List<string>();
        if (hit.TryGetProperty("chains", out var chArr) && chArr.ValueKind == JsonValueKind.Array)
        {
            foreach (var c in chArr.EnumerateArray())
            {
                if (c.ValueKind == JsonValueKind.String)
                    rawChains.Add(SanitizeDisplay(c.GetString() ?? ""));
            }
        }

        // Mihomo reports chains exit -> entry; reverse to entry -> exit
        rawChains.Reverse();
        if (rawChains.Count > 8)
        {
            var collapsed = rawChains.Take(7).ToList();
            collapsed.Add("…");
            collapsed.Add(rawChains[^1]);
            rawChains = collapsed;
        }

        return new ClashRouteEvidence(
            Domain: domain,
            SourceIP: sourceIP,
            SourcePort: sourcePort,
            Rule: string.IsNullOrEmpty(rule) ? "—" : rule,
            RulePayload: payload,
            Chains: rawChains,
            ControlEndpoint: controlEndpoint,
            CheckedAt: DateTimeOffset.Now);
    }

    private static async Task<(string Body, string Endpoint)> QueryClashConnectionsAsync(CancellationToken ct)
    {
        // 1. Try Clash Verge Rev Windows named pipes
        string[] pipeNames = ["verge-mihomo", "clash-verge-service"];
        foreach (var pipeName in pipeNames)
        {
            try
            {
                using var pipe = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
                using var pipeCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                pipeCts.CancelAfter(TimeSpan.FromSeconds(2));
                await pipe.ConnectAsync(pipeCts.Token);
                var body = await SendHttp10GetConnectionsAsync(pipe, pipeCts.Token);
                return (body, $@"\\.\pipe\{pipeName}");
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                throw;
            }
            catch
            {
                // Try next pipe or HTTP fallback
            }
        }

        // 2. Fallback: read-only local Mihomo/Clash HTTP controller ports (127.0.0.1:9097, 127.0.0.1:9090)
        int[] localPorts = [9097, 9090];
        foreach (var port in localPorts)
        {
            try
            {
                using var tcp = new TcpClient();
                using var httpCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                httpCts.CancelAfter(TimeSpan.FromSeconds(2));
                await tcp.ConnectAsync(IPAddress.Loopback, port, httpCts.Token);
                var body = await SendHttp10GetConnectionsAsync(tcp.GetStream(), httpCts.Token);
                return (body, $"http://127.0.0.1:{port}");
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                throw;
            }
            catch
            {
                // Try next
            }
        }

        throw new InvalidOperationException(
            "未检测到正在运行的 Clash Verge / Mihomo 本地控制接口（已检查命名管道 \\\\.\\pipe\\verge-mihomo 及本机 9097/9090 端口）。");
    }

    private static async Task<string> SendHttp10GetConnectionsAsync(Stream stream, CancellationToken ct)
    {
        var req = "GET /connections HTTP/1.0\r\nHost: localhost\r\nConnection: close\r\n\r\n"u8.ToArray();
        await stream.WriteAsync(req, ct);
        await stream.FlushAsync(ct);

        using var ms = new MemoryStream();
        var buf = new byte[8192];
        while (true)
        {
            int n = await stream.ReadAsync(buf, ct);
            if (n <= 0) break;
            if (ms.Length + n > MaxResponseBytes)
                throw new InvalidOperationException("Clash /connections 响应超过 2 MiB 安全上限。");
            ms.Write(buf, 0, n);
        }

        return ParseHttp10Response(ms.ToArray());
    }

    private static string ParseHttp10Response(byte[] raw)
    {
        var sep = "\r\n\r\n"u8;
        int headerEnd = raw.AsSpan().IndexOf(sep);
        if (headerEnd < 0 || headerEnd > MaxHeaderBytes)
            throw new InvalidOperationException("Clash 控制接口返回的 HTTP 响应头无效。");

        var headerText = Encoding.ASCII.GetString(raw, 0, headerEnd);
        var headerLines = headerText.Split("\r\n");
        if (headerLines.Length == 0 ||
            !(headerLines[0].StartsWith("HTTP/1.0 200", StringComparison.Ordinal) ||
              headerLines[0].StartsWith("HTTP/1.1 200", StringComparison.Ordinal)))
        {
            throw new InvalidOperationException($"Clash 控制接口返回非 200 状态（{headerLines.FirstOrDefault()}），如已设置 API Secret 请改用命名管道。");
        }

        int? expectedLen = null;
        foreach (var line in headerLines.Skip(1))
        {
            if (line.StartsWith("Transfer-Encoding:", StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("不支持的 Transfer-Encoding 响应。");
            if (line.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase) &&
                int.TryParse(line[(line.IndexOf(':') + 1)..].Trim(), out int len))
            {
                expectedLen = len;
            }
        }

        var bodyBytes = raw.AsSpan(headerEnd + 4);
        if (expectedLen is int exp && bodyBytes.Length != exp)
            throw new InvalidOperationException("Clash 响应体长度与 Content-Length 不一致。");

        return Encoding.UTF8.GetString(bodyBytes);
    }

    private static string GetString(JsonElement obj, string prop) =>
        obj.TryGetProperty(prop, out var v) && v.ValueKind == JsonValueKind.String ? v.GetString() ?? "" : "";

    private static string GetStringOrNumber(JsonElement obj, string prop)
    {
        if (!obj.TryGetProperty(prop, out var v)) return "";
        return v.ValueKind switch
        {
            JsonValueKind.String => v.GetString() ?? "",
            JsonValueKind.Number => v.GetRawText(),
            _ => ""
        };
    }

    public static string SanitizeDisplay(string input)
    {
        if (string.IsNullOrEmpty(input)) return "";
        var sb = new StringBuilder(input.Length);
        int count = 0;
        foreach (var rune in input.EnumerateRunes())
        {
            if (Rune.IsControl(rune)) continue;
            if (count >= 64)
            {
                sb.Append('…');
                break;
            }
            sb.Append(rune.ToString());
            count++;
        }
        return sb.ToString().Trim();
    }
}
