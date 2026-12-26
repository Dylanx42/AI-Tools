using WinNetworkWorkbench.Core.Services;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class PresetEditingTests : IDisposable
{
    private readonly string _directory = Path.Combine(Path.GetTempPath(), "WinNetworkWorkbench.Tests", Guid.NewGuid().ToString("N"));

    [Fact]
    public void EditingPreservesIdentityAndPersistsNewAddress()
    {
        var store = new SettingsStore(_directory);
        var original = store.SavePreset("adapter", "adapter", "办公", "192.0.2.1", "255.255.255.0", null);
        var edited = store.EditPreset(original.Id, "备用", "192.0.2.3", "255.255.255.0", "192.0.2.254");

        var reloaded = new SettingsStore(_directory);
        Assert.Equal(original.Id, edited.Id);
        Assert.Equal(original.ServiceId, edited.ServiceId);
        Assert.Equal(edited, reloaded.Read(settings => Assert.Single(settings.SavedIPv4Presets)));
        Assert.Contains(edited.Id, reloaded.Read(settings => settings.RecentPresets["adapter"]));
        Assert.Null(reloaded.Read(settings => settings.LastOperation));
    }

    [Fact]
    public void RejectedEditDoesNotChangeSavedPreset()
    {
        var store = new SettingsStore(_directory);
        var original = store.SavePreset("adapter", "adapter", "办公", "192.0.2.1", "255.255.255.0", null);
        store.SavePreset("adapter", "adapter", "家庭", "192.0.2.2", "255.255.255.0", null);

        Assert.Throws<InvalidOperationException>(() =>
            store.EditPreset(original.Id, "家庭", "192.0.2.3", "255.255.255.0", null));
        Assert.Throws<InvalidOperationException>(() =>
            store.EditPreset(original.Id, "备用", "192.0.2.3", "255.0.255.0", null));

        var reloaded = new SettingsStore(_directory);
        Assert.Equal(original, reloaded.Read(settings => settings.SavedIPv4Presets.Single(p => p.Id == original.Id)));
    }

    public void Dispose()
    {
        if (Directory.Exists(_directory)) Directory.Delete(_directory, recursive: true);
    }
}
