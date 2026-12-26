using WinNetworkWorkbench.Core.Validation;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class NetValidationTests
{
    [Theory]
    [InlineData("192.168.1.1", true)]
    [InlineData("10.0.0.1", true)]
    [InlineData("255.255.255.255", true)]
    [InlineData("0.0.0.0", true)]
    [InlineData("010.0.0.1", false)]
    [InlineData("192.168.1.256", false)]
    [InlineData("192.168.1", false)]
    [InlineData("192.168.1.1 ", false)]
    [InlineData("192.168.1.1\0", false)]
    public void StrictIPv4Parsing(string input, bool expected)
    {
        Assert.Equal(expected, IPv4Math.TryParseIPv4(input, out _));
    }

    [Theory]
    [InlineData("255.255.255.0", true, 24)]
    [InlineData("255.255.255.252", true, 30)]
    [InlineData("255.255.255.255", true, 32)]
    [InlineData("128.0.0.0", true, 1)]
    [InlineData("0.0.0.0", false, 0)]
    [InlineData("255.0.255.0", false, 0)]
    [InlineData("255.255.255.1", false, 0)]
    public void ContiguousSubnetMaskValidation(string maskStr, bool expectedValid, int expectedBits)
    {
        bool ok = IPv4Math.IsValidSubnetMask(maskStr, out var m);
        Assert.Equal(expectedValid, ok);
        if (ok) Assert.Equal(expectedBits, IPv4Math.MaskToPrefixLength(m));
    }

    [Theory]
    [InlineData("0.0.0.0")]
    [InlineData("1.2.3.999")]
    [InlineData("host;other")]
    [InlineData("host|other")]
    [InlineData("host..")]
    [InlineData("host..test")]
    [InlineData("0x7f000001")]
    [InlineData("192.0.2.010")]
    [InlineData("192.0.2.1:80")]
    [InlineData("host\0name")]
    [InlineData("foo.123")]
    [InlineData("-bad.example.com")]
    public void TargetValidatorRejectsInjectionAndInvalidInputs(string bad)
    {
        var (norm, err) = TargetValidator.ValidateHostOrIP(bad);
        Assert.Null(norm);
        Assert.NotNull(err);
    }

    [Theory]
    [InlineData("10.0.0.1", "10.0.0.1")]
    [InlineData("example.com", "example.com")]
    [InlineData("core-sw01.lab.internal.", "core-sw01.lab.internal.")]
    public void TargetValidatorAcceptsValidTargets(string input, string expected)
    {
        var (norm, err) = TargetValidator.ValidateHostOrIP(input);
        Assert.Null(err);
        Assert.Equal(expected, norm);
    }

    [Fact]
    public void CidrExpansionRulesAndLimits()
    {
        var (h32, b32, e32) = CIDRExpander.ParseCIDR("10.1.2.3/32");
        Assert.Null(e32);
        Assert.Equal(32, b32);
        Assert.Equal(["10.1.2.3"], h32);

        var (h31, b31, e31) = CIDRExpander.ParseCIDR("10.1.2.0/31");
        Assert.Null(e31);
        Assert.Equal(31, b31);
        Assert.Equal(["10.1.2.0", "10.1.2.1"], h31);

        var (h24, _, e24) = CIDRExpander.ParseCIDR("192.168.10.0/24");
        Assert.Null(e24);
        Assert.Equal(254, h24!.Count);
        Assert.Equal("192.168.10.1", h24[0]);
        Assert.Equal("192.168.10.254", h24[^1]);

        var (h22, _, e22) = CIDRExpander.ParseCIDR("10.20.0.0/22");
        Assert.Null(e22);
        Assert.Equal(1022, h22!.Count);

        Assert.NotNull(CIDRExpander.ParseCIDR("10.20.0.0/21").Error);
        Assert.NotNull(CIDRExpander.ParseCIDR("10.0.0.0/16").Error);
        Assert.NotNull(CIDRExpander.ParseCIDR("0.0.0.0/0").Error);
        Assert.NotNull(CIDRExpander.ParseCIDR("-10.0.0.0/24").Error);
    }

    [Theory]
    [InlineData("192.0.2.1/ +24")]
    [InlineData("192.0.2.1/ 24")]
    [InlineData("192.0.2.1/24/32")]
    [InlineData("192.0.2.1/24\0")]
    [InlineData("192.0.2.1/33")]
    public void InvalidPrefixProducesNoHosts(string input)
    {
        var (hosts, _, error) = CIDRExpander.ParseCIDR(input);
        Assert.Null(hosts);
        Assert.NotNull(error);
    }

    [Fact]
    public void ExistingTargetsCountTowardLimitAndNulRejectsEntireInput()
    {
        var parsed = CIDRExpander.ParseTargetList("HOST.test 192.0.2.0/30", 2, new HashSet<string> { "host.test" });
        Assert.Equal("192.0.2.1", Assert.Single(parsed.Targets));
        Assert.Equal(1, parsed.DuplicateCount);
        Assert.Equal(1, parsed.TruncatedCount);
        Assert.Single(parsed.Rejected);
        var invalid = CIDRExpander.ParseTargetList("192.0.2.1\0\n192.0.2.2");
        Assert.Empty(invalid.Targets);
        Assert.Single(invalid.Rejected);
    }

    [Fact]
    public void LargerCallerLimitCannotExceedGlobalTargetLimit()
    {
        const int limit = TargetValidator.MaxExpandedTargets;
        var names = Enumerable.Range(0, limit + 1).Select(i => $"host{i}.test");
        var parsed = CIDRExpander.ParseTargetList(string.Join(" ", names), 20_000);
        Assert.Equal(limit, parsed.Targets.Count);
        Assert.Equal($"host{limit - 1}.test", parsed.Targets[^1]);
        Assert.Equal(1, parsed.TruncatedCount);
        Assert.Contains("列表上限", Assert.Single(parsed.Rejected).Reason);

        var existing = names.Take(limit - 1).ToHashSet();
        var range = CIDRExpander.ParseTargetList("192.0.2.0/30", int.MaxValue, existing);
        Assert.Equal("192.0.2.1", Assert.Single(range.Targets));
        Assert.Equal(1, range.TruncatedCount);
        Assert.Contains("列表上限", Assert.Single(range.Rejected).Reason);
    }

    [Fact]
    public void TargetListDeduplicatesAndPreservesOrder()
    {
        var parsed = CIDRExpander.ParseTargetList("# comment\n10.0.0.2, 10.0.0.1\t10.0.0.2\n10.0.0.1/32; bad@token");
        Assert.Equal(["10.0.0.2", "10.0.0.1"], parsed.Targets);
        Assert.Equal(2, parsed.DuplicateCount);
        Assert.Single(parsed.Rejected);
    }

    [Theory]
    [InlineData("10.1.2.3", "私网 RFC1918")]
    [InlineData("172.16.0.1", "私网 RFC1918")]
    [InlineData("192.168.1.1", "私网 RFC1918")]
    [InlineData("100.64.0.1", "共享地址 CGNAT")]
    [InlineData("169.254.1.2", "链路本地")]
    [InlineData("127.0.0.1", "环回")]
    [InlineData("192.0.0.9", "公网")]
    [InlineData("192.0.0.10", "公网")]
    [InlineData("192.0.0.1", "协议保留")]
    [InlineData("224.0.0.1", "组播")]
    [InlineData("255.255.255.255", "广播")]
    [InlineData("8.8.8.8", "公网")]
    public void IPv4ScopeClassifiesCorrectly(string ip, string expected)
    {
        Assert.Equal(expected, IPv4Scope.Classify(ip));
    }
}
