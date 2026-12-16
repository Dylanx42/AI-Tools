using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Services;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class PreviewTests : IDisposable
{
    private readonly string dir = Directory.CreateTempSubdirectory().FullName;
    public void Dispose() => Directory.Delete(dir, true);

    [Theory]
    [InlineData("null")]
    [InlineData("{\"savedIPv4Presets\":[")]
    public void UnreadableSettingsSurviveAppearanceChanges(string original)
    {
        var path = Path.Combine(dir, "settings.json");
        File.WriteAllText(path, original);
        var store = new SettingsStore(dir);
        var error = Record.Exception(() => store.Update(d => d.Theme = WorkbenchTheme.Dark));
        Assert.Equal(original, File.ReadAllText(path));
        Assert.IsType<InvalidOperationException>(error);
    }

    [Fact]
    public async Task InvalidTargetCannotReusePreviousHops()
    {
        using var trace = new MtrEngine(new WindowsAdapterInventory(new SettingsStore(dir)));
        trace.Start("127.0.0.1", 1);
        await WaitUntil(() => !trace.IsRunning);
        var first = trace.GetSnapshot();
        Assert.NotEmpty(first.Hops);
        var context = new LocalNetworkContext(DateTimeOffset.Now, DefaultExit.Absent(), [], [], null);
        var payload = ReportExporter.BuildMtrPayload(first, context);
        var csv = ReportExporter.ToCsv(payload);
        Assert.Contains("127.0.0.1", csv);
        Assert.Contains(payload.GeneratedAt.ToString("O"), csv);
        trace.Start("invalid target!", 1);
        Assert.NotNull(trace.GetSnapshot().ErrorMessage);
        Assert.Empty(trace.GetSnapshot().Hops);
    }

    [Fact]
    public async Task RestartIgnoresCancelledRun()
    {
        using var trace = new MtrEngine(new WindowsAdapterInventory(new SettingsStore(dir)));
        trace.Start("127.0.0.1", null);
        await WaitUntil(() => trace.GetSnapshot().CurrentRound > 0);
        trace.Stop();
        trace.Start("127.0.0.2", 2);
        await WaitUntil(() => !trace.IsRunning);
        var result = trace.GetSnapshot();
        Assert.Equal("已完成", result.Phase);
        Assert.Equal(2, result.CurrentRound);
        Assert.Equal("127.0.0.2", Assert.Single(result.Hops).Address);
    }

    [Fact]
    public void LoopbackAndMixedImportsKeepDraft()
    {
        const string draft = "127.0.0.2\ninvalid!";
        using var ping = new PingTopEngine(new WindowsAdapterInventory(new SettingsStore(dir)), dir);
        var local = ping.AddTargetsFromText("127.0.0.1");
        Assert.Equal(draft, PingPreview.DraftAfterImport(draft, true, local.Rejected));
        var mixed = ping.AddTargetsFromText(draft);
        Assert.Equal((1, 0, 1), mixed);
        Assert.Equal(draft, PingPreview.DraftAfterImport(draft, false, mixed.Rejected));
        Assert.Empty(PingPreview.DraftAfterImport("127.0.0.3", false, 0));
    }

    [Fact]
    public void PageFiveContainsTarget101AndEmptyFilterResetsPage()
    {
        using var ping = new PingTopEngine(new WindowsAdapterInventory(new SettingsStore(dir)), dir);
        var targets = Enumerable.Range(1, 101).Select(i => $"127.0.0.{i}");
        Assert.Equal(101, ping.AddTargetsFromText(string.Join("\n", targets)).Added);
        var rows = ping.GetSnapshot().Items.ToArray();
        var last = PingPreview.GetPage(rows, 4);
        Assert.Equal(5, last.Pages);
        Assert.Equal("127.0.0.101", Assert.Single(last.Rows).TargetInput);
        var empty = PingPreview.GetPage([], 4);
        Assert.Empty(empty.Rows);
        Assert.Equal(0, empty.Page);
    }

    private static async Task WaitUntil(Func<bool> done)
    {
        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10));
        while (!done()) await Task.Delay(15, timeout.Token);
    }
}
