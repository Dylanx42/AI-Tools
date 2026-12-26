using System.Text.RegularExpressions;
using WinNetworkWorkbench.Desktop;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class SmokeArgumentTests
{
    [Fact]
    public void NetworkPreviewHasOneActiveAndOneDisconnectedAdapter()
    {
        var (adapters, exit, tunnels) = SmokePreview.Network();
        // 与网络概览按 RunningIPv4 计数的口径一致，漏掉未连接接口也要失败。
        Assert.Equal((1, 2), (adapters.Count(adapter => adapter.RunningIPv4 != null), adapters.Count));
        var disconnected = Assert.Single(adapters, adapter => adapter.RunningIPv4 == null);
        Assert.True(disconnected.IsWiFi);
        Assert.False(disconnected.LinkActive);
        Assert.False(exit.IsTunnel);
        Assert.Equal(0, tunnels);
    }

    [Theory]
    [InlineData("0123456789abcdef0123456789abcdef", true)]
    [InlineData("", false)]
    [InlineData("0123456789abcdef0123456789abcde", false)]
    [InlineData("0123456789abcdef0123456789abcdef0", false)]
    [InlineData("0123456789abcdef0123456789abcdeg", false)]
    [InlineData("..", false)]
    [InlineData(@"..\outside", false)]
    [InlineData(@"C:\outside", false)]
    [InlineData(@"\\server\share", false)]
    [InlineData("0123456789abcdef0123456789abcdef/../app", false)]
    [InlineData("0123456789abcdef0123456789abcdef\n", false)]
    [InlineData("0123456789abcdef0123456789abcdef --extra", false)]
    public void BuildIdRejectsPathsAndExtraArguments(string input, bool expected)
    {
        using var script = new StreamReader(typeof(SmokeArgumentTests).Assembly
            .GetManifestResourceStream("smoke-winui.ps1")!);
        var declaration = Regex.Match(script.ReadToEnd(),
            @"\[ValidatePattern\('([^']+)'\)\]\s*\[string\]\s*\$BuildId\b");
        Assert.True(declaration.Success, "缺少构建编号校验");
        Assert.Equal(expected, Regex.IsMatch(input, declaration.Groups[1].Value, RegexOptions.IgnoreCase));
    }
}
