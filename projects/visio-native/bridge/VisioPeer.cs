using System.Diagnostics;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

// Run inside the signed-in Visio user's desktop. No remote command execution.
if (args.Length != 2 || !Path.IsPathFullyQualified(args[1]) ||
    !Path.GetFileName(args[1]).Equals("VisioMCPServer.dll", StringComparison.OrdinalIgnoreCase))
    throw new ArgumentException("Usage: dotnet VisioPeer.dll SESSION.json ABSOLUTE_VisioMCPServer.dll");
if (Process.GetCurrentProcess().SessionId == 0)
    throw new InvalidOperationException("Visio requires the interactive desktop session.");
var ticket = JsonSerializer.Deserialize<Ticket>(File.ReadAllText(args[0]))!;
if (DateTimeOffset.UtcNow.ToUnixTimeSeconds() >= ticket.expires)
    throw new InvalidOperationException("Expired relay ticket.");
using var tcp = new TcpClient();
using var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(15));
await tcp.ConnectAsync(IPAddress.Parse(ticket.host), ticket.port, deadline.Token);
using var tls = new SslStream(tcp.GetStream(), false, (_, cert, _, _) =>
    cert != null && CryptographicOperations.FixedTimeEquals(
        cert.GetCertHash(HashAlgorithmName.SHA256), Convert.FromHexString(ticket.cert)));
await tls.AuthenticateAsClientAsync(new SslClientAuthenticationOptions {
    TargetHost = "VisioRelay", EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13
}, deadline.Token);
await tls.WriteAsync(Encoding.ASCII.GetBytes(ticket.token + "\n"), deadline.Token);
var start = new ProcessStartInfo(Environment.ProcessPath!) {
    UseShellExecute = false, RedirectStandardInput = true, RedirectStandardOutput = true
};
start.ArgumentList.Add(args[1]);
using var server = Process.Start(start) ?? throw new InvalidOperationException("Could not launch Visio MCP.");
Console.Error.WriteLine($"Visio MCP pid {server.Id}, desktop session {server.SessionId}, IP {tcp.Client.LocalEndPoint} -> {tcp.Client.RemoteEndPoint}");
async Task Input()
{
    try { await tls.CopyToAsync(server.StandardInput.BaseStream); }
    finally { server.StandardInput.Close(); }
}
try {
    var input = Input();
    var output = server.StandardOutput.BaseStream.CopyToAsync(tls);
    var first = await Task.WhenAny(input, output);
    await first;
    if (first == input && !server.HasExited) server.WaitForExit(3000);
} finally {
    if (!server.HasExited) server.Kill(entireProcessTree: true);
}
record Ticket(string host, int port, string cert, string token, long expires);
