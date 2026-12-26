using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.Core.Services;

public sealed class PersistedSettings
{
    public List<IPv4Preset> SavedIPv4Presets { get; set; } = [];
    public Dictionary<string, List<string>> RecentPresets { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    public Dictionary<string, string> InterfaceAliases { get; set; } = new(StringComparer.OrdinalIgnoreCase);
    public WorkbenchTheme Theme { get; set; } = WorkbenchTheme.System;
    public bool WinUiSidebarExpanded { get; set; } = true;

    internal PersistedSettings Copy() => new()
    {
        SavedIPv4Presets = [.. SavedIPv4Presets],
        RecentPresets = RecentPresets.ToDictionary(p => p.Key, p => p.Value.ToList(), StringComparer.OrdinalIgnoreCase),
        InterfaceAliases = new(InterfaceAliases, StringComparer.OrdinalIgnoreCase),
        Theme = Theme,
        WinUiSidebarExpanded = WinUiSidebarExpanded
    };
}

public sealed class SettingsStore
{
    private const int MaxBytes = 8 * 1024 * 1024;
    private readonly object _sync = new();
    private string SettingsPath => Path.Combine(StorageDirectory, "settings.json");
    private PersistedSettings _data = new();
    private byte[]? _original;
    private bool _updating;
    internal Action? BeforeCommit { get; set; }

    public string? LoadError { get; }
    public string StorageDirectory { get; } = "";
    public PersistedSettings Data { get { lock (_sync) return _data.Copy(); } }

    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true,
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) }
    };

    // 报告和目标组也使用 JsonOptions，仅设置文件要求所有字段均能回写。
    private static readonly JsonSerializerOptions SettingsOptions = new(JsonOptions)
    {
        UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow
    };

    public SettingsStore(string? storageDirectoryOverride = null)
        : this(storageDirectoryOverride, () => Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData))
    {
    }

    internal SettingsStore(string? storageDirectoryOverride, Func<string> localApplicationData)
    {
        try
        {
            var root = storageDirectoryOverride ?? localApplicationData();
            // 调用方也可能已经拼接了应用子目录，不能把相对路径补全到工作目录。
            if (string.IsNullOrWhiteSpace(root) || !Path.IsPathFullyQualified(root))
            {
                LoadError = "本地设置目录不可用，已禁止保存。";
                return;
            }
            StorageDirectory = Path.GetFullPath(storageDirectoryOverride ?? Path.Combine(root, "WinIPSwitcher.WinUI"));
            Directory.CreateDirectory(StorageDirectory);
            LocalFileSave.RejectLink(StorageDirectory);
            _original = ReadCurrent();
            if (_original is null) return;

            var text = new UTF8Encoding(false, true).GetString(_original);
            using var doc = JsonDocument.Parse(text.StartsWith('\uFEFF') ? text[1..] : text);
            CheckKeys(doc.RootElement);
            var loaded = doc.RootElement.Deserialize<PersistedSettings>(SettingsOptions) ?? throw new JsonException();
            Validate(loaded);
            _data = loaded.Copy();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException
            or ArgumentException or InvalidOperationException or System.Security.SecurityException)
        {
            LoadError = "设置读取失败，已禁止保存。请检查 settings.json 后重启应用。";
        }
    }

    // 反序列化会静默保留重名属性的最后一个值，先检查原始对象。
    private static void CheckKeys(JsonElement element)
    {
        if (element.ValueKind == JsonValueKind.Object)
        {
            var keys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var field in element.EnumerateObject())
            {
                if (!keys.Add(field.Name)) throw new JsonException();
                CheckKeys(field.Value);
            }
        }
        else if (element.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in element.EnumerateArray()) CheckKeys(item);
        }
    }

    private static bool ValidKey(string? key) =>
        !string.IsNullOrWhiteSpace(key) && key == key.Trim() && !key.Any(char.IsControl);

    private static string CleanName(string? raw)
    {
        var name = (raw ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim();
        if (name.Length is 0 or > 80 || name.Any(char.IsControl))
            throw new InvalidOperationException("预设名称须为 1 至 80 个字符，不能包含控制字符。");
        return name;
    }

    private static void Validate(PersistedSettings settings)
    {
        if (settings.SavedIPv4Presets is null || settings.RecentPresets is null ||
            settings.InterfaceAliases is null || !Enum.IsDefined(settings.Theme))
            throw new InvalidOperationException("设置格式无效。");

        var owners = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var names = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);
        foreach (var p in settings.SavedIPv4Presets)
        {
            if (p is null || !ValidKey(p.Id) || !ValidKey(p.ServiceId) || !owners.TryAdd(p.Id, p.ServiceId) ||
                CleanName(p.Name) != p.Name ||
                ManualIPv4.Parse(p.Address, p.Mask, p.Router).Value is not { } manual ||
                manual.Address != p.Address || manual.SubnetMask != p.Mask || manual.Gateway != p.Router)
                throw new InvalidOperationException("预设标识或 IPv4 参数无效。");

            if (!names.TryGetValue(p.ServiceId, out var used))
                names[p.ServiceId] = used = new(StringComparer.OrdinalIgnoreCase);
            if (!used.Add(p.Name)) throw new InvalidOperationException("同一网卡下存在同名预设。");
        }

        foreach (var (key, recent) in settings.RecentPresets)
        {
            if (!ValidKey(key) || recent is null || recent.Count > 2 ||
                recent.Any(id => id is null || !owners.TryGetValue(id, out var owner) ||
                    !string.Equals(owner, key, StringComparison.OrdinalIgnoreCase)) ||
                recent.Distinct(StringComparer.OrdinalIgnoreCase).Count() != recent.Count)
                throw new InvalidOperationException("最近预设记录无效。");
        }
        foreach (var (key, alias) in settings.InterfaceAliases)
        {
            if (!ValidKey(key) || string.IsNullOrWhiteSpace(alias) || alias.Any(char.IsControl))
                throw new InvalidOperationException("网卡别名无效。");
        }
    }

    public void Update(Action<PersistedSettings> mutator)
    {
        lock (_sync)
        {
            if (LoadError is not null) throw new InvalidOperationException(LoadError);
            if (_updating) throw new InvalidOperationException("不能嵌套更新设置。");
            _updating = true;
            try
            {
                var draft = _data.Copy();
                mutator(draft);
                Validate(draft);
                // 回调可能保留草稿引用，提交时隔离所有可变集合。
                var next = draft.Copy();
                var bytes = JsonSerializer.SerializeToUtf8Bytes(next, SettingsOptions);
                if (bytes.Length > MaxBytes) throw new InvalidOperationException("设置文件超过 8 MiB。");
                LocalFileSave.Save(SettingsPath, _original, bytes, "设置", BeforeCommit);
                _original = bytes;
                _data = next;
            }
            finally { _updating = false; }
        }
    }

    public T Read<T>(Func<PersistedSettings, T> reader) => reader(Data);

    public string? GetAlias(string serviceId)
    {
        lock (_sync) return _data.InterfaceAliases.GetValueOrDefault(serviceId);
    }

    public void SetAlias(string serviceId, string? rawAlias)
    {
        var cleaned = (rawAlias ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim();
        Update(d =>
        {
            if (cleaned.Length == 0) d.InterfaceAliases.Remove(serviceId);
            else d.InterfaceAliases[serviceId] = cleaned;
        });
    }

    public IPv4Preset SavePreset(
        string serviceId, string serviceRecoveryKey, string rawName,
        string address, string mask, string? gateway, bool overwriteIfDuplicate = false)
    {
        if (!ValidKey(serviceId) || !ValidKey(serviceRecoveryKey))
            throw new InvalidOperationException("网卡标识无效。");
        var name = CleanName(rawName);
        var (manual, error) = ManualIPv4.Parse(address, mask, gateway);
        if (manual is null) throw new InvalidOperationException(error ?? "IPv4 参数无效。");

        IPv4Preset saved = null!;
        Update(d =>
        {
            int idx = d.SavedIPv4Presets.FindIndex(p =>
                string.Equals(p.ServiceId, serviceId, StringComparison.OrdinalIgnoreCase) &&
                string.Equals(p.Name, name, StringComparison.OrdinalIgnoreCase));
            if (idx >= 0)
            {
                if (!overwriteIfDuplicate)
                    throw new InvalidOperationException($"该网卡下已存在同名预设「{name}」。");
                saved = d.SavedIPv4Presets[idx] with
                    { Address = manual.Address, Mask = manual.SubnetMask, Router = manual.Gateway };
                d.SavedIPv4Presets[idx] = saved;
            }
            else
            {
                saved = new IPv4Preset(Guid.NewGuid().ToString(), serviceId, name,
                    manual.Address, manual.SubnetMask, manual.Gateway);
                d.SavedIPv4Presets.Add(saved);
            }
            MarkRecent(d, serviceRecoveryKey, saved.Id);
        });
        return saved;
    }

    public IPv4Preset RenamePreset(string presetId, string rawNewName) =>
        EditPresetCore(presetId, rawNewName, null);

    public IPv4Preset EditPreset(string presetId, string name, string address, string mask, string? gateway)
    {
        var (manual, error) = ManualIPv4.Parse(address, mask, gateway);
        if (manual is null) throw new InvalidOperationException(error ?? "IPv4 参数无效。");
        return EditPresetCore(presetId, name, manual);
    }

    private IPv4Preset EditPresetCore(string presetId, string rawNewName, ManualIPv4? manual)
    {
        var name = CleanName(rawNewName);
        IPv4Preset updated = null!;
        Update(d =>
        {
            int idx = d.SavedIPv4Presets.FindIndex(p => string.Equals(p.Id, presetId, StringComparison.OrdinalIgnoreCase));
            if (idx < 0) throw new InvalidOperationException("未找到指定的预设。");
            var current = d.SavedIPv4Presets[idx];
            updated = manual is null ? current with { Name = name }
                : current with { Name = name, Address = manual.Address, Mask = manual.SubnetMask, Router = manual.Gateway };
            d.SavedIPv4Presets[idx] = updated;
        });
        return updated;
    }

    public void DeletePreset(string presetId)
    {
        Update(d =>
        {
            if (d.SavedIPv4Presets.RemoveAll(p => string.Equals(p.Id, presetId, StringComparison.OrdinalIgnoreCase)) == 0)
                throw new InvalidOperationException("未找到指定的预设。");
            foreach (var list in d.RecentPresets.Values)
                list.RemoveAll(id => string.Equals(id, presetId, StringComparison.OrdinalIgnoreCase));
        });
    }

    public void RecordRecentPreset(string serviceKey, string presetId) =>
        Update(d => MarkRecent(d, serviceKey, presetId));

    private static void MarkRecent(PersistedSettings d, string key, string id)
    {
        if (!d.RecentPresets.TryGetValue(key, out var list)) d.RecentPresets[key] = list = [];
        list.RemoveAll(value => string.Equals(value, id, StringComparison.OrdinalIgnoreCase));
        list.Insert(0, id);
        if (list.Count > 2) list.RemoveRange(2, list.Count - 2);
    }

    private byte[]? ReadCurrent()
    {
        try
        {
            LocalFileSave.RejectLink(SettingsPath);
            using var stream = new FileStream(SettingsPath, FileMode.Open, FileAccess.Read, FileShare.Read);
            long length = stream.Length;
            if (length > MaxBytes) throw new IOException("设置文件超过 8 MiB。");
            var bytes = new byte[(int)length];
            stream.ReadExactly(bytes);
            return bytes;
        }
        catch (FileNotFoundException) { return null; }
    }
}
