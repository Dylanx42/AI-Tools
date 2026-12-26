using WinNetworkWorkbench.Core.Services;
using Xunit;

namespace WinNetworkWorkbench.Tests;

public sealed class PresetEditingTests : IDisposable
{
    private readonly TestSettingsDirectory _folder = new();

    [Fact]
    public void EditingPreservesIdentityAndPersistsNewAddress()
    {
        var store = new SettingsStore(_folder.Root);
        var original = store.SavePreset("adapter", "adapter", "办公", "192.0.2.1", "255.255.255.0", null);
        var edited = store.EditPreset(original.Id, "备用", "192.0.2.3", "255.255.255.0", "192.0.2.254");

        var reloaded = new SettingsStore(_folder.Root);
        Assert.Equal(original.Id, edited.Id);
        Assert.Equal(original.ServiceId, edited.ServiceId);
        Assert.Equal(edited, reloaded.Read(settings => Assert.Single(settings.SavedIPv4Presets)));
        Assert.Contains(edited.Id, reloaded.Read(settings => settings.RecentPresets["adapter"]));
        Assert.Null(reloaded.LoadError);
    }

    [Fact]
    public void RejectedEditDoesNotChangeSavedPreset()
    {
        var store = new SettingsStore(_folder.Root);
        var original = store.SavePreset("adapter", "adapter", "办公", "192.0.2.1", "255.255.255.0", null);
        store.SavePreset("adapter", "adapter", "家庭", "192.0.2.2", "255.255.255.0", null);

        Assert.Throws<InvalidOperationException>(() =>
            store.EditPreset(original.Id, "家庭", "192.0.2.3", "255.255.255.0", null));
        Assert.Throws<InvalidOperationException>(() =>
            store.EditPreset(original.Id, "备用", "192.0.2.3", "255.0.255.0", null));

        var reloaded = new SettingsStore(_folder.Root);
        Assert.Equal(original, reloaded.Read(settings => settings.SavedIPv4Presets.Single(p => p.Id == original.Id)));
    }

    [Theory]
    [InlineData("", "adapter", "名称")]
    [InlineData(" \t", "adapter", "名称")]
    [InlineData("adapter", "", "名称")]
    [InlineData("adapter", "adapter", "\r\n ")]
    [InlineData("adapter", "adapter", "内\0嵌")]
    [InlineData("adapter", "adapter", "内\t嵌")]
    public void InvalidIdentityOrNameDoesNotCreateSettings(string service, string key, string name)
    {
        var store = new SettingsStore(_folder.Root);
        Assert.Throws<InvalidOperationException>(() =>
            store.SavePreset(service, key, name, "192.0.2.1", "255.255.255.0", null));
        Assert.Empty(store.Data.SavedIPv4Presets);
        Assert.False(File.Exists(_folder.FilePath));
    }

    [Theory]
    [InlineData("0.0.0.0", "255.255.255.0", "")]
    [InlineData("192.0.2.01", "255.255.255.0", "")]
    [InlineData("192.0.2.1", "0.0.0.0", "")]
    [InlineData("192.0.2.1", "255.0.255.0", "")]
    [InlineData("192.0.2.1", "255.255.255.0", "0.0.0.0")]
    [InlineData("192.0.2.1", "255.255.255.0", "192.0.2.256")]
    public void InvalidOverwriteAndEditPreserveOriginal(string address, string mask, string router)
    {
        var store = new SettingsStore(_folder.Root);
        var saved = store.SavePreset("a", "a", "办公", "192.0.2.1", "255.255.255.0", null);
        var before = File.ReadAllBytes(_folder.FilePath);
        Assert.Throws<InvalidOperationException>(() => store.SavePreset("a", "a", "办公", address, mask, router, true));
        Assert.Throws<InvalidOperationException>(() => store.EditPreset(saved.Id, "备用", address, mask, router));
        Assert.Equal(saved, Assert.Single(store.Data.SavedIPv4Presets));
        Assert.Equal(before, File.ReadAllBytes(_folder.FilePath));
    }

    [Fact]
    public void NameLimitMatchesEditorAndDuplicateIsScopedToAdapter()
    {
        var store = new SettingsStore(_folder.Root);
        var name = new string('A', 80);
        var saved = store.SavePreset("a", "a", name, " 192.0.2.1 ", "255.255.255.255", " ");
        Assert.Equal("", saved.Router);
        Assert.Equal("192.0.2.1", saved.Address);
        Assert.Throws<InvalidOperationException>(() => store.RenamePreset(saved.Id, name + "B"));
        Assert.Throws<InvalidOperationException>(() =>
            store.SavePreset("A", "A", name.ToLowerInvariant(), "192.0.2.2", "255.255.255.254", null));
        var other = store.SavePreset("b", "b", name, "192.0.2.2", "255.255.255.254", null);
        var updated = store.SavePreset("A", "A", name.ToLowerInvariant(), "192.0.2.3", "255.255.255.254", null, true);
        Assert.Equal(saved.Id, updated.Id);
        Assert.Equal(saved.Name, updated.Name);
        Assert.NotEqual(other.Id, updated.Id);
        Assert.Equal(updated.Id, Assert.Single(store.Data.RecentPresets["a"]));
    }

    [Fact]
    public void RecentPresetsAreBoundedDeduplicatedAndPrunedOnDelete()
    {
        var store = new SettingsStore(_folder.Root);
        var saved = Enumerable.Range(1, 3).Select(i =>
            store.SavePreset("a", "a", $"预设{i}", $"192.0.2.{i}", "255.255.255.0", null)).ToArray();
        Assert.Equal(new[] { saved[2].Id, saved[1].Id }, store.Data.RecentPresets["A"]);
        store.RecordRecentPreset("A", saved[1].Id);
        Assert.Equal(new[] { saved[1].Id, saved[2].Id }, store.Data.RecentPresets["a"]);
        store.DeletePreset(saved[1].Id);
        Assert.Throws<InvalidOperationException>(() => store.RecordRecentPreset("a", saved[1].Id));
        Assert.Throws<InvalidOperationException>(() => store.RenamePreset(saved[1].Id, "不存在"));
        var reloaded = new SettingsStore(_folder.Root);
        Assert.Equal(saved[2].Id, Assert.Single(reloaded.Data.RecentPresets["A"]));
        Assert.Equal(2, reloaded.Data.SavedIPv4Presets.Count);
    }

    public void Dispose() => _folder.Dispose();
}
