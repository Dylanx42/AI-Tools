using System.Text.Json;
using System.Text.Json.Serialization;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.Core.Services;

public sealed class PersistedSettings
{
    public List<IPv4Preset> SavedIPv4Presets { get; set; } = [];
    public Dictionary<string, IPv4Configuration> PreviousIPv4Configurations { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    public PendingRecoveryRecord? PendingRecovery { get; set; }
    public OperationSnapshot? LastOperation { get; set; }
    public bool Unread { get; set; }
    public string? SelectedAdapterId { get; set; }
    public Dictionary<string, List<string>> RecentPresets { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    public Dictionary<string, string> InterfaceAliases { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    public WorkbenchTheme Theme { get; set; } = WorkbenchTheme.System;
    public bool WinUiSidebarExpanded { get; set; } = true;
    public WorkbenchIconKind Icon { get; set; } = WorkbenchIconKind.Original;
    public GlobalShortcutChoice GlobalShortcut { get; set; } = GlobalShortcutChoice.CtrlAltI;
}

public sealed class SettingsStore
{
    private readonly object _sync = new();
    private readonly string _settingsPath;

    public string? LoadError { get; private set; }

    private void EnsureWritable()
    {
        if (LoadError != null) throw new InvalidOperationException(LoadError);
    }

    public string StorageDirectory { get; }
    public PersistedSettings Data { get; private set; }

    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) }
    };

    public SettingsStore(string? storageDirectoryOverride = null)
    {
        StorageDirectory = storageDirectoryOverride
            ?? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "WinIPSwitcher");

        Directory.CreateDirectory(StorageDirectory);
        _settingsPath = Path.Combine(StorageDirectory, "settings.json");
        Data = LoadInternal();
    }

    private PersistedSettings LoadInternal()
    {
        try
        {
            var json = File.ReadAllText(_settingsPath);
            var loaded = JsonSerializer.Deserialize<PersistedSettings>(json, JsonOptions) ?? throw new JsonException();
            if (loaded.SavedIPv4Presets is null || loaded.SavedIPv4Presets.Any(p => p is null))
                throw new JsonException();
            // Ensure case-insensitive dictionaries after deserialization
            loaded.PreviousIPv4Configurations = new Dictionary<string, IPv4Configuration>(
                loaded.PreviousIPv4Configurations, StringComparer.OrdinalIgnoreCase);
            loaded.RecentPresets = new Dictionary<string, List<string>>(
                loaded.RecentPresets, StringComparer.OrdinalIgnoreCase);
            loaded.InterfaceAliases = new Dictionary<string, string>(
                loaded.InterfaceAliases, StringComparer.OrdinalIgnoreCase);
            if (loaded.LastOperation is not null && loaded.LastOperation.Phase.IsBusy())
            {
                loaded.Unread = true;
            }
            return loaded;
        }
        catch (FileNotFoundException) { return new PersistedSettings(); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or ArgumentException)
        {
            LoadError = "设置读取失败，已禁止保存。请检查 settings.json 后重启应用。";
            return new PersistedSettings();
        }
    }

    public void Update(Action<PersistedSettings> mutator)
    {
        lock (_sync)
        {
            EnsureWritable();
            mutator(Data);
            SaveLocked();
        }
    }

    public T Read<T>(Func<PersistedSettings, T> reader)
    {
        lock (_sync)
        {
            return reader(Data);
        }
    }

    public string? GetAlias(string serviceId)
    {
        lock (_sync)
        {
            return Data.InterfaceAliases.TryGetValue(serviceId, out var alias) && !string.IsNullOrWhiteSpace(alias)
                ? alias
                : null;
        }
    }

    public void SetAlias(string serviceId, string? rawAlias)
    {
        var cleaned = (rawAlias ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim();
        Update(d =>
        {
            if (string.IsNullOrEmpty(cleaned))
                d.InterfaceAliases.Remove(serviceId);
            else
                d.InterfaceAliases[serviceId] = cleaned;
        });
    }

    public IPv4Preset SavePreset(
        string serviceId,
        string serviceRecoveryKey,
        string rawName,
        string address,
        string mask,
        string? gateway,
        bool overwriteIfDuplicate = false)
    {
        var name = (rawName ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim();
        if (string.IsNullOrEmpty(name) || name.IndexOf('\0') >= 0)
            throw new InvalidOperationException("请输入有效的预设名称。");

        var (manual, err) = ManualIPv4.Parse(address, mask, gateway);
        if (manual is null)
            throw new InvalidOperationException(err ?? "静态 IPv4 参数无效。");

        IPv4Preset saved = null!;
        lock (_sync)
        {
            EnsureWritable();
            var existingIdx = Data.SavedIPv4Presets.FindIndex(p =>
                string.Equals(p.ServiceId, serviceId, StringComparison.OrdinalIgnoreCase) &&
                string.Equals(p.Name, name, StringComparison.OrdinalIgnoreCase));

            if (existingIdx >= 0)
            {
                if (!overwriteIfDuplicate)
                    throw new InvalidOperationException($"该网卡下已存在同名预设「{name}」，请换个名称或右键重命名原预设。");

                var prev = Data.SavedIPv4Presets[existingIdx];
                saved = prev with { Address = manual.Address, Mask = manual.SubnetMask, Router = manual.Gateway };
                Data.SavedIPv4Presets[existingIdx] = saved;
            }
            else
            {
                saved = new IPv4Preset(
                    Id: Guid.NewGuid().ToString(),
                    ServiceId: serviceId,
                    Name: name,
                    Address: manual.Address,
                    Mask: manual.SubnetMask,
                    Router: manual.Gateway);
                Data.SavedIPv4Presets.Add(saved);
            }

            if (!Data.RecentPresets.TryGetValue(serviceRecoveryKey, out var recent))
            {
                recent = [];
                Data.RecentPresets[serviceRecoveryKey] = recent;
            }
            recent.RemoveAll(id => string.Equals(id, saved.Id, StringComparison.OrdinalIgnoreCase));
            recent.Insert(0, saved.Id);
            if (recent.Count > 2) recent.RemoveRange(2, recent.Count - 2);

            SaveLocked();
        }
        return saved;
    }

    public IPv4Preset RenamePreset(string presetId, string rawNewName)
        => EditPresetCore(presetId, rawNewName, null);

    public IPv4Preset EditPreset(string presetId, string name, string address, string mask, string? gateway)
    {
        var (manual, error) = ManualIPv4.Parse(address, mask, gateway);
        if (manual == null) throw new InvalidOperationException(error ?? "IPv4 参数无效。");
        return EditPresetCore(presetId, name, manual);
    }

    private IPv4Preset EditPresetCore(string presetId, string rawNewName, ManualIPv4? manual)
    {
        var name = (rawNewName ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim();
        if (string.IsNullOrEmpty(name) || name.IndexOf('\0') >= 0)
            throw new InvalidOperationException("预设名称不能为空。");

        lock (_sync)
        {
            EnsureWritable();
            int idx = Data.SavedIPv4Presets.FindIndex(p => string.Equals(p.Id, presetId, StringComparison.OrdinalIgnoreCase));
            if (idx < 0)
                throw new InvalidOperationException("未找到指定的预设。");

            var current = Data.SavedIPv4Presets[idx];
            bool conflict = Data.SavedIPv4Presets.Any(p =>
                !string.Equals(p.Id, presetId, StringComparison.OrdinalIgnoreCase) &&
                string.Equals(p.ServiceId, current.ServiceId, StringComparison.OrdinalIgnoreCase) &&
                string.Equals(p.Name, name, StringComparison.OrdinalIgnoreCase));
            if (conflict)
                throw new InvalidOperationException($"该网卡下已存在同名预设「{name}」。");

            var updated = manual == null ? current with { Name = name }
                : current with { Name = name, Address = manual.Address, Mask = manual.SubnetMask, Router = manual.Gateway };
            Data.SavedIPv4Presets[idx] = updated;
            try { SaveLocked(); }
            catch { Data.SavedIPv4Presets[idx] = current; throw; }
            return updated;
        }
    }

    public void DeletePreset(string presetId)
    {
        lock (_sync)
        {
            EnsureWritable();
            Data.SavedIPv4Presets.RemoveAll(p => string.Equals(p.Id, presetId, StringComparison.OrdinalIgnoreCase));
            foreach (var list in Data.RecentPresets.Values)
            {
                list.RemoveAll(id => string.Equals(id, presetId, StringComparison.OrdinalIgnoreCase));
            }
            SaveLocked();
        }
    }

    public void RecordRecentPreset(string serviceKey, string presetId)
    {
        Update(d =>
        {
            if (!d.RecentPresets.TryGetValue(serviceKey, out var list))
            {
                list = [];
                d.RecentPresets[serviceKey] = list;
            }
            list.RemoveAll(id => string.Equals(id, presetId, StringComparison.OrdinalIgnoreCase));
            list.Insert(0, presetId);
            if (list.Count > 2) list.RemoveRange(2, list.Count - 2);
        });
    }

    public void PromotePendingRecoveryIfMatched(IReadOnlyList<AdapterService> catalog)
    {
        lock (_sync)
        {
            EnsureWritable();
            var pending = Data.PendingRecovery;
            if (pending is null) return;
            var match = catalog.FirstOrDefault(s =>
                string.Equals(s.RecoveryKey, pending.ServiceKey, StringComparison.OrdinalIgnoreCase));
            if (match is not null && match.Config.ValueEquals(pending.Target))
            {
                Data.PreviousIPv4Configurations[pending.ServiceKey] = pending.Original;
                Data.PendingRecovery = null;
                SaveLocked();
            }
        }
    }

    private void SaveLocked()
    {
        Directory.CreateDirectory(StorageDirectory);
        var json = JsonSerializer.Serialize(Data, JsonOptions);
        var tmp = _settingsPath + $".{Guid.NewGuid():N}.tmp";
        File.WriteAllText(tmp, json);
        File.Move(tmp, _settingsPath, overwrite: true);
    }
}
