using WinNetworkWorkbench.Core.Models;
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
    [InlineData("-oN")]
    [InlineData("--script=vuln")]
    [InlineData("-f")]
    [InlineData("-i")]
    [InlineData("-p")]
    [InlineData("0.0.0.0")]
    [InlineData("1.2.3.999")]
    [InlineData("host;whoami")]
    [InlineData("host|cat")]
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
    [InlineData("core-sw01.lab.internal.", "core-sw01.lab.internal")]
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

    [Fact]
    public void TargetListDeduplicatesAndPreservesOrder()
    {
        var parsed = CIDRExpander.ParseTargetList("# comment\n10.0.0.2, 10.0.0.1\t10.0.0.2\n10.0.0.1/32; bad@token");
        Assert.Equal(["10.0.0.2", "10.0.0.1"], parsed.Targets);
        Assert.Equal(2, parsed.DuplicateCount);
        Assert.Single(parsed.Rejected);
    }

    [Fact]
    public void PortSpecValidationAndHardCap()
    {
        var (ports, err) = TargetValidator.ExpandPorts("443,22,8000-8002,22");
        Assert.Null(err);
        Assert.Equal([22, 443, 8000, 8001, 8002], ports);
        Assert.Equal("22,443,8000-8002", TargetValidator.FormatPortSpec(ports!));

        Assert.NotNull(TargetValidator.ExpandPorts("-22").Error);
        Assert.NotNull(TargetValidator.ExpandPorts("0").Error);
        Assert.NotNull(TargetValidator.ExpandPorts("65536").Error);
        Assert.NotNull(TargetValidator.ExpandPorts("1-2000").Error); // > 1024 cap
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
