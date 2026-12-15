using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using WinNetworkWorkbench.Core.Models;
using WinNetworkWorkbench.Core.Native;
using WinNetworkWorkbench.Core.Services;
using WinNetworkWorkbench.Core.Validation;

namespace WinNetworkWorkbench.App;

public sealed class WorkbenchController : IDisposable
{
    public const string AppVersion = "2.5.0-win.1";

    private readonly SynchronizationContext _uiContext;
    private readonly Action<int, string?> _openMainWindow;
    private readonly Action _toggleQuickEntry;
    private readonly Action _requestQuit;
    private readonly Action<WorkbenchTheme> _onThemeChanged;
    private readonly Action<WorkbenchIconKind> _onIconChanged;
    private readonly Action<GlobalShortcutChoice> _onShortcutChanged;
    private readonly Action<int, bool, bool> _onTrayBadgeChanged;
    private readonly Func<IWin32Window> _dialogOwner;

    private readonly object _netSync = new();
    private readonly List<Action<string>> _subscribers = [];
    private readonly object _subLock = new();
    private readonly System.Threading.Timer _pingBroadcastTimer;
    private volatile PingTopSnapshot? _pendingPingSnap;

    public SettingsStore Settings { get; }
    public WindowsAdapterInventory Inventory { get; }
    public RouteLedger Ledger { get; }
    public SwitchMonitor Monitor { get; }
    public PingTopEngine PingTop { get; }
    public MtrEngine Mtr { get; }
    public NmapEngine Nmap { get; }
    public JointDiagnosisEngine Joint { get; }

    private List<AdapterService> _catalog = [];
    private List<TunnelInterfaceInfo> _tunnels = [];
    private DefaultExit _defaultExit = DefaultExit.Absent();
    private string? _selectedAdapterId;
    private OwnedRoute? _ownedRoute;
    private LocalNetworkContext _diagnosticContext;
    private DateTimeOffset _lastCatalogRefresh = DateTimeOffset.MinValue;
    private string _activeTab = "pingTop";
    private string? _initialPingFilter;

    public WorkbenchController(
        SynchronizationContext uiContext,
        Action<int, string?> openMainWindow,
        Action toggleQuickEntry,
        Action requestQuit,
        Action<WorkbenchTheme> onThemeChanged,
        Action<WorkbenchIconKind> onIconChanged,
        Action<GlobalShortcutChoice> onShortcutChanged,
        Action<int, bool, bool> onTrayBadgeChanged,
        Func<IWin32Window> dialogOwner)
    {
        _uiContext = uiContext;
        _openMainWindow = openMainWindow;
        _toggleQuickEntry = toggleQuickEntry;
        _requestQuit = requestQuit;
        _onThemeChanged = onThemeChanged;
        _onIconChanged = onIconChanged;
        _onShortcutChanged = onShortcutChanged;
        _onTrayBadgeChanged = onTrayBadgeChanged;
        _dialogOwner = dialogOwner;

        Settings = new SettingsStore();
        Inventory = new WindowsAdapterInventory(Settings);
        Ledger = new RouteLedger(Settings.StorageDirectory);
        Monitor = new SwitchMonitor(Inventory, Settings, Ledger, new UacElevatedExecutor());
        PingTop = new PingTopEngine(Inventory, Settings.StorageDirectory);
        Mtr = new MtrEngine(Inventory);
        Nmap = new NmapEngine(Inventory);
        Joint = new JointDiagnosisEngine(Inventory);

        _diagnosticContext = new LocalNetworkContext(DateTimeOffset.Now, DefaultExit.Absent(), [], [], null);

        // Wire live state pushes
        Monitor.ReportChanged += report =>
        {
            if (report.Phase.IsTerminal())
            {
                _ = Task.Run(() => RefreshNetworkCatalog(force: true));
            }
            BroadcastEvent("net.updated", BuildNetworkStateObject());
            UpdateTrayBadge();
        };

        PingTop.StateChanged += snap =>
        {
            _pendingPingSnap = snap;
            UpdateTrayBadge();
        };

        _pingBroadcastTimer = new System.Threading.Timer(_ =>
        {
            var snap = Interlocked.Exchange(ref _pendingPingSnap, null);
            if (snap is not null)
            {
                BroadcastEvent("ping.updated", snap);
            }
        }, null, 120, 120);

        Mtr.StateChanged += snap => BroadcastEvent("mtr.updated", snap);
        Nmap.StateChanged += snap => BroadcastEvent("nmap.updated", snap);
        Joint.StateChanged += snap => BroadcastEvent("joint.updated", snap);

        RefreshNetworkCatalog(force: true);
    }

    public void Subscribe(Action<string> postJson)
    {
        lock (_subLock) _subscribers.Add(postJson);
    }

    public void Unsubscribe(Action<string> postJson)
    {
        lock (_subLock) _subscribers.Remove(postJson);
    }

    public void ApplyStartupArgs(string[] args)
    {
        if (args.Length == 2 && string.Equals(args[0], "--ping-group", StringComparison.OrdinalIgnoreCase))
        {
            var name = args[1];
            PingTop.TryLoadGroupByName(name);
            _activeTab = "pingTop";
        }
    }

    public void NotifyTabSwitchFromHost(int tabIndex, string? pingFilter = null)
    {
        _activeTab = tabIndex switch
        {
            0 => "network",
            1 => "pingTop",
            2 => "mtr",
            3 => "nmap",
            4 => "joint",
            _ => "pingTop"
        };
        if (pingFilter is not null) _initialPingFilter = pingFilter;
        BroadcastEvent("app.navigate", new { tab = _activeTab, tabIndex, pingFilter });
    }

    public void RefreshNetworkCatalog(bool force = false)
    {
        lock (_netSync)
        {
            if (!force && (DateTimeOffset.Now - _lastCatalogRefresh).TotalMilliseconds < 1000)
                return;
            _lastCatalogRefresh = DateTimeOffset.Now;
        }

        try
        {
            var adapters = Inventory.EnumerateAdapters().ToList();
            var tunnels = Inventory.EnumerateTunnels().ToList();
            var exit = Inventory.ReadDefaultExit();
            var owned = Ledger.ReadRecord();
            var diagCtx = Inventory.CaptureContext();

            if (!Monitor.IsBusy)
            {
                Settings.PromotePendingRecoveryIfMatched(adapters);
            }

            lock (_netSync)
            {
                _catalog = adapters;
                _tunnels = tunnels;
                _defaultExit = exit;
                _ownedRoute = owned;
                _diagnosticContext = diagCtx;

                // Selection priority matching macOS AppDelegate
                var savedId = _selectedAdapterId ?? Settings.Read(d => d.SelectedAdapterId);
                var picked =
                    adapters.FirstOrDefault(a => string.Equals(a.Id, savedId, StringComparison.OrdinalIgnoreCase) && a.DevicePresent)
                    ?? adapters.FirstOrDefault(a => a.Wired && a.UsbProduct is not null && a.DevicePresent)
                    ?? adapters.FirstOrDefault(a => a.Wired && a.DevicePresent)
                    ?? adapters.FirstOrDefault(a => a.DevicePresent)
                    ?? adapters.FirstOrDefault();

                _selectedAdapterId = picked?.Id;
                if (_selectedAdapterId is not null)
                {
                    Settings.Update(d => d.SelectedAdapterId = _selectedAdapterId);
                }
            }

            BroadcastEvent("net.updated", BuildNetworkStateObject());
            UpdateTrayBadge();
        }
        catch
        {
            // Keep last valid snapshot
        }
    }

    public async Task<string> HandleRpcAsync(string rawMessage)
    {
        string id = "";
        try
        {
            var node = JsonNode.Parse(rawMessage)?.AsObject();
            if (node is null) return MakeError("", "无效的消息格式。");

            id = node["id"]?.GetValue<string>() ?? "";
            var method = node["method"]?.GetValue<string>() ?? "";
            var p = node["params"]?.AsObject() ?? new JsonObject();

            object? result = method switch
            {
                // ==================== App & System ====================
                "app.getInitialState" => BuildInitialState(),
                "app.setTheme" => HandleSetTheme(p),
                "app.setIcon" => HandleSetIcon(p),
                "app.setGlobalShortcut" => HandleSetShortcut(p),
                "app.openMainWindow" => HandleOpenMain(p),
                "app.toggleQuickEntry" => HandleToggleQuick(),
                "app.quit" => HandleQuit(),
                "app.copyText" => await RunOnUiThreadAsync(() =>
                {
                    var text = p["text"]?.GetValue<string>() ?? "";
                    if (!string.IsNullOrEmpty(text)) Clipboard.SetText(text);
                    return (object)new { ok = true };
                }),
                "app.readClipboardText" => await RunOnUiThreadAsync(() =>
                {
                    string txt = ReadClipboardBestText();
                    return (object)new { text = txt };
                }),
                "app.saveFile" => await HandleSaveFileAsync(p),
                "app.openTextFile" => await HandleOpenTextFileAsync(p),

                // ==================== Network Config (Tab 1) ====================
                "net.refresh" => await Task.Run(() => { RefreshNetworkCatalog(force: true); return BuildNetworkStateObject(); }),
                "net.selectAdapter" => HandleSelectAdapter(p),
                "net.setAlias" => HandleSetAlias(p),
                "net.preparePlan" => HandlePreparePlan(p),
                "net.preparePreset" => HandlePreparePreset(p),
                "net.prepareRestore" => HandlePrepareRestore(p),
                "net.prepareUndoRoute" => HandlePrepareUndoRoute(p),
                "net.prepareAuthProbe" => HandlePrepareAuthProbe(),
                "net.cancelDraft" => HandleCancelDraft(),
                "net.submitPlan" => await HandleSubmitPlanAsync(p),
                "net.savePreset" => HandleSavePreset(p),
                "net.renamePreset" => HandleRenamePreset(p),
                "net.deletePreset" => HandleDeletePreset(p),
                "net.markRead" => HandleMarkRead(),
                "net.clearRouteLedgerManual" => HandleForceClearLedger(),

                // ==================== PingTop (Tab 2) ====================
                "ping.getState" => PingTop.GetSnapshot(),
                "ping.addTargets" => HandlePingAddTargets(p),
                "ping.importClipboard" => await HandlePingImportClipboardAsync(),
                "ping.start" => RunVoid(() => PingTop.StartMonitoring()),
                "ping.pauseResume" => RunVoid(() => PingTop.PauseOrResumeGlobal()),
                "ping.stop" => RunVoid(() => PingTop.StopMonitoring()),
                "ping.toggleHostPaused" => RunVoid(() => PingTop.ToggleHostPaused(Str(p, "id"))),
                "ping.setHostChecked" => RunVoid(() => PingTop.SetHostChecked(Str(p, "id"), Bool(p, "checked"))),
                "ping.setHostsChecked" => HandlePingSetHostsChecked(p),
                "ping.removeHost" => RunVoid(() => PingTop.RemoveHost(Str(p, "id"))),
                "ping.clearStats" => RunVoid(() => PingTop.ClearStats()),
                "ping.clearAll" => RunVoid(() => PingTop.ClearAllTargets()),
                "ping.markBaseline" => RunVoid(() => PingTop.MarkBaseline()),
                "ping.clearBaseline" => RunVoid(() => PingTop.ClearBaseline()),
                "ping.updateSettings" => HandlePingUpdateSettings(p),
                "ping.saveGroup" => HandlePingSaveGroup(p),
                "ping.renameGroup" => RunVoid(() => PingTop.RenameGroup(Str(p, "id"), Str(p, "name"))),
                "ping.deleteGroup" => RunVoid(() => PingTop.DeleteGroup(Str(p, "id"))),
                "ping.loadGroup" => HandlePingLoadGroup(p),
                "ping.startDiscovery" => await HandlePingStartDiscoveryAsync(p),
                "ping.stopDiscovery" => RunVoid(() => PingTop.StopDiscovery()),
                "ping.matchChecklist" => PingChecklistMatcher.Match(Str(p, "text"), PingTop.GetSnapshot().Items),
                "ping.buildHandover" => HandlePingBuildHandover(p),
                "ping.exportReport" => await HandlePingExportAsync(p),

                // ==================== MTR (Tab 3) ====================
                "mtr.getState" => Mtr.GetSnapshot(),
                "mtr.updateOptions" => HandleMtrUpdateOptions(p),
                "mtr.start" => HandleMtrStart(p),
                "mtr.stop" => RunVoid(() => Mtr.Stop()),
                "mtr.clear" => RunVoid(() => Mtr.Clear()),
                "mtr.checkClash" => await HandleMtrCheckClashAsync(p),
                "mtr.exportReport" => await HandleMtrExportAsync(p),

                // ==================== Nmap (Tab 4) ====================
                "nmap.getState" => Nmap.GetSnapshot(),
                "nmap.updateInputs" => HandleNmapUpdateInputs(p),
                "nmap.start" => RunVoid(() => Nmap.Start(OptStr(p, "confirmedSignature"))),
                "nmap.stop" => RunVoid(() => Nmap.Stop()),
                "nmap.clear" => RunVoid(() => Nmap.Clear()),
                "nmap.exportReport" => await HandleNmapExportAsync(p),

                // ==================== Joint Diagnosis (Tab 5) ====================
                "joint.getState" => Joint.GetSnapshot(),
                "joint.updateInputs" => HandleJointUpdateInputs(p),
                "joint.start" => RunVoid(() => Joint.Start()),
                "joint.stop" => RunVoid(() => Joint.Stop()),
                "joint.exportReport" => await HandleJointExportAsync(p),

                // ==================== Cross-Tab Transfer ====================
                "transfer.send" => HandleTransfer(p),

                _ => throw new InvalidOperationException($"未知的 RPC 方法：{method}")
            };

            return JsonSerializer.Serialize(new { id, ok = true, result }, SettingsStore.JsonOptions);
        }
        catch (Exception ex)
        {
            return MakeError(id, ex.Message);
        }
    }

    // ==================== Handlers ====================

    private object BuildInitialState()
    {
        var theme = Settings.Read(d => d.Theme);
        var icon = Settings.Read(d => d.Icon);
        var shortcut = Settings.Read(d => d.GlobalShortcut);
        var tools = ToolLocator.ProbeInventory();
        return new
        {
            version = AppVersion,
            storageDirectory = Settings.StorageDirectory,
            isAdmin = UacElevatedExecutor.IsRunningAsAdministrator(),
            theme,
            effectiveDark = NativeWindowHelper.ResolveEffectiveDark(theme),
            icon,
            globalShortcut = (int)shortcut,
            activeTab = _activeTab,
            initialPingFilter = _initialPingFilter,
            tools,
            network = BuildNetworkStateObject(),
            ping = PingTop.GetSnapshot(),
            mtr = Mtr.GetSnapshot(),
            nmap = Nmap.GetSnapshot(),
            joint = Joint.GetSnapshot()
        };
    }

    private object BuildNetworkStateObject()
    {
        lock (_netSync)
        {
            var presets = Settings.Read(d => d.SavedIPv4Presets.ToList());
            var prevMap = Settings.Read(d => new Dictionary<string, IPv4Configuration>(d.PreviousIPv4Configurations));
            var recentMap = Settings.Read(d => d.RecentPresets.ToDictionary(kv => kv.Key, kv => kv.Value.ToList()));
            var lastOp = Settings.Read(d => d.LastOperation);
            var unread = Settings.Read(d => d.Unread);

            var selected = _catalog.FirstOrDefault(a => string.Equals(a.Id, _selectedAdapterId, StringComparison.OrdinalIgnoreCase));
            var canRestoreMap = new Dictionary<string, bool>();
            foreach (var a in _catalog)
            {
                bool hasRoute = a.Wired && _ownedRoute is not null &&
                    string.Equals(_ownedRoute.ServiceKey, a.RecoveryKey, StringComparison.OrdinalIgnoreCase);
                bool hasPrev = prevMap.TryGetValue(a.RecoveryKey, out var prevCfg) && !prevCfg.ValueEquals(a.Config);
                canRestoreMap[a.Id] = a.SupportsIPv4Configuration && a.CanConfigure && a.DevicePresent && (hasRoute || hasPrev);
            }

            return new
            {
                adapters = _catalog,
                selectedAdapterId = _selectedAdapterId,
                tunnels = _tunnels,
                defaultExit = _defaultExit,
                ownedRoute = _ownedRoute,
                presets,
                previousConfigs = prevMap,
                recentPresets = recentMap,
                canRestoreMap,
                report = Monitor.Report,
                lastOperation = lastOp,
                unread,
                diagnosticInterfaces = _diagnosticContext.Interfaces,
                selectedMatchedPreset = selected is null ? null : presets.FirstOrDefault(pr =>
                    string.Equals(pr.ServiceId, selected.Id, StringComparison.OrdinalIgnoreCase) &&
                    selected.Config.IsManual &&
                    string.Equals(pr.Address, selected.Config.Address, StringComparison.Ordinal) &&
                    string.Equals(pr.Mask, selected.Config.SubnetMask, StringComparison.Ordinal) &&
                    string.Equals(pr.Router, selected.Config.Gateway, StringComparison.Ordinal))
            };
        }
    }

    private object HandleSetTheme(JsonObject p)
    {
        var raw = Str(p, "theme");
        var theme = raw.ToLowerInvariant() switch
        {
            "light" => WorkbenchTheme.Light,
            "dark" => WorkbenchTheme.Dark,
            _ => WorkbenchTheme.System
        };
        Settings.Update(d => d.Theme = theme);
        _uiContext.Post(_ => _onThemeChanged(theme), null);
        var effectiveDark = NativeWindowHelper.ResolveEffectiveDark(theme);
        BroadcastEvent("app.updated", new { theme, effectiveDark });
        return new { theme, effectiveDark };
    }

    private object HandleSetIcon(JsonObject p)
    {
        var raw = Str(p, "icon");
        if (!Enum.TryParse<WorkbenchIconKind>(raw, ignoreCase: true, out var icon))
            icon = WorkbenchIconKind.Original;
        Settings.Update(d => d.Icon = icon);
        _uiContext.Post(_ => _onIconChanged(icon), null);
        BroadcastEvent("app.updated", new { icon });
        return new { icon };
    }

    private object HandleSetShortcut(JsonObject p)
    {
        int code = p["choice"]?.GetValue<int>() ?? 0;
        var choice = Enum.IsDefined(typeof(GlobalShortcutChoice), code)
            ? (GlobalShortcutChoice)code
            : GlobalShortcutChoice.CtrlAltI;
        Settings.Update(d => d.GlobalShortcut = choice);
        _uiContext.Post(_ => _onShortcutChanged(choice), null);
        BroadcastEvent("app.updated", new { globalShortcut = (int)choice });
        return new { globalShortcut = (int)choice };
    }

    private object HandleOpenMain(JsonObject p)
    {
        int tabIndex = p["tabIndex"]?.GetValue<int>() ?? 1;
        var filter = OptStr(p, "pingFilter");
        _uiContext.Post(_ => _openMainWindow(tabIndex, filter), null);
        return new { ok = true };
    }

    private object HandleToggleQuick()
    {
        _uiContext.Post(_ => _toggleQuickEntry(), null);
        return new { ok = true };
    }

    private object HandleQuit()
    {
        _uiContext.Post(_ => _requestQuit(), null);
        return new { ok = true };
    }

    private object HandleSelectAdapter(JsonObject p)
    {
        var id = Str(p, "id");
        lock (_netSync)
        {
            if (_catalog.Any(a => string.Equals(a.Id, id, StringComparison.OrdinalIgnoreCase)))
            {
                _selectedAdapterId = id;
                Settings.Update(d => d.SelectedAdapterId = id);
            }
        }
        BroadcastEvent("net.updated", BuildNetworkStateObject());
        return BuildNetworkStateObject();
    }

    private object HandleSetAlias(JsonObject p)
    {
        var id = Str(p, "id");
        var alias = OptStr(p, "alias");
        Settings.SetAlias(id, alias);
        RefreshNetworkCatalog(force: true);
        return BuildNetworkStateObject();
    }

    private object HandlePreparePlan(JsonObject p)
    {
        var service = GetAdapterByIdOrSelected(OptStr(p, "adapterId"));
        var mode = Str(p, "mode");
        var savePresetName = OptStr(p, "savePresetName");
        var routeDest = OptStr(p, "routeDestination")?.Trim() ?? "";
        var routeGw = OptStr(p, "routeGateway")?.Trim() ?? "";

        IPv4Configuration target;
        if (string.Equals(mode, "dhcp", StringComparison.OrdinalIgnoreCase))
        {
            target = IPv4Configuration.Dhcp;
        }
        else
        {
            var (manual, err) = ManualIPv4.Parse(Str(p, "address"), Str(p, "mask"), OptStr(p, "gateway"));
            if (manual is null) throw new InvalidOperationException(err ?? "IPv4 参数无效。");
            target = manual.ToConfiguration(service.Config.DnsServers);
        }

        // Default exit preview warning / block
        if (!target.ValueEquals(service.Config))
        {
            if (_defaultExit.Kind == DefaultExitKind.Unknown)
                throw new InvalidOperationException("当前内核 IPv4 默认出口未知，出于安全保护拒绝改写。");
            if (_defaultExit.Kind == DefaultExitKind.Interface &&
                _defaultExit.InterfaceLuid == service.InterfaceLuid &&
                !service.IsWiFi)
            {
                throw new InvalidOperationException($"网卡「{service.DisplayName}」正在承载系统默认出口，请使用独立维护有线接口。");
            }
        }

        var routePlan = RouteActionPlan.None;
        if (!string.IsNullOrEmpty(routeDest) || !string.IsNullOrEmpty(routeGw))
        {
            if (service.IsWiFi)
                throw new InvalidOperationException("临时路由仅支持有线维护接口。");
            if (_ownedRoute is not null)
                throw new InvalidOperationException($"当前已有受管临时路由 {_ownedRoute.Intent.Prefix}，请先撤销后再添加新路由。");

            var (intent, intentErr) = RouteIntent.Create(service, routeDest, routeGw);
            if (intent is null) throw new InvalidOperationException(intentErr ?? "临时路由参数无效。");
            RoutePolicy.Validate(intent, service, target, Inventory.ReadKernelRoutes(), live: false);
            routePlan = new RouteActionPlan(RouteActionKind.Add, AddIntent: intent);
        }

        var plan = new SwitchPlan(
            OperationId: Guid.NewGuid().ToString(),
            Title: $"变更方案 · {service.DisplayName}",
            Service: service,
            Target: target,
            RouteAction: routePlan,
            SavePresetName: savePresetName);

        return Monitor.Prepare(plan);
    }

    private object HandlePreparePreset(JsonObject p)
    {
        var presetId = Str(p, "presetId");
        var preset = Settings.Read(d => d.SavedIPv4Presets.FirstOrDefault(x => x.Id == presetId))
            ?? throw new InvalidOperationException("未找到指定的预设。");
        var service = GetAdapterByIdOrSelected(preset.ServiceId);
        var (manual, err) = ManualIPv4.Parse(preset.Address, preset.Mask, preset.Router);
        if (manual is null) throw new InvalidOperationException(err ?? "预设参数无效。");

        var target = manual.ToConfiguration(service.Config.DnsServers);
        Settings.RecordRecentPreset(service.RecoveryKey, preset.Id);
        var plan = new SwitchPlan(
            OperationId: Guid.NewGuid().ToString(),
            Title: $"应用预设「{preset.Name}」· {service.DisplayName}",
            Service: service,
            Target: target,
            RouteAction: RouteActionPlan.None);

        return Monitor.Prepare(plan);
    }

    private object HandlePrepareRestore(JsonObject p)
    {
        var service = GetAdapterByIdOrSelected(OptStr(p, "adapterId"));
        var prev = Settings.Read(d => d.PreviousIPv4Configurations.TryGetValue(service.RecoveryKey, out var c) ? c : null);
        var owned = Ledger.ReadRecord();
        bool hasOwnedOnService = service.Wired && owned is not null &&
            string.Equals(owned.ServiceKey, service.RecoveryKey, StringComparison.OrdinalIgnoreCase);

        if (prev is null && !hasOwnedOnService)
            throw new InvalidOperationException("该网卡当前没有可恢复的历史配置或受管临时路由。");

        var target = prev ?? service.Config;
        var routePlan = hasOwnedOnService
            ? new RouteActionPlan(RouteActionKind.Remove, RemoveRoute: owned)
            : RouteActionPlan.None;

        var plan = new SwitchPlan(
            OperationId: Guid.NewGuid().ToString(),
            Title: $"恢复上次配置 · {service.DisplayName}",
            Service: service,
            Target: target,
            RouteAction: routePlan,
            IsRestore: true);

        return Monitor.Prepare(plan);
    }

    private object HandlePrepareUndoRoute(JsonObject p)
    {
        var service = GetAdapterByIdOrSelected(OptStr(p, "adapterId"));
        var owned = Ledger.ReadRecord() ?? throw new InvalidOperationException("当前没有受管临时路由记录。");
        if (!service.Wired) throw new InvalidOperationException("临时路由仅支持有线维护接口。");

        var plan = new SwitchPlan(
            OperationId: Guid.NewGuid().ToString(),
            Title: $"撤销受管临时路由 · {owned.Intent.Prefix}",
            Service: service,
            Target: service.Config,
            RouteAction: new RouteActionPlan(RouteActionKind.Remove, RemoveRoute: owned),
            IsRestore: true);

        return Monitor.Prepare(plan);
    }

    private object HandlePrepareAuthProbe()
    {
        var service = GetAdapterByIdOrSelected(null);
        var plan = new SwitchPlan(
            OperationId: Guid.NewGuid().ToString(),
            Title: "仅验证系统管理员授权（UAC）",
            Service: service,
            Target: service.Config,
            RouteAction: RouteActionPlan.None,
            IsProbe: true);

        return Monitor.Prepare(plan);
    }

    private object HandleCancelDraft()
    {
        Monitor.CancelDraft();
        BroadcastEvent("net.updated", BuildNetworkStateObject());
        return BuildNetworkStateObject();
    }

    private async Task<object> HandleSubmitPlanAsync(JsonObject p)
    {
        bool confirmedWiFi = Bool(p, "confirmedWiFi");
        var report = await Monitor.SubmitAsync(confirmedWiFi);
        RefreshNetworkCatalog(force: true);
        return report;
    }

    private object HandleSavePreset(JsonObject p)
    {
        var service = GetAdapterByIdOrSelected(OptStr(p, "adapterId"));
        var preset = Settings.SavePreset(
            serviceId: service.Id,
            serviceRecoveryKey: service.RecoveryKey,
            rawName: Str(p, "name"),
            address: Str(p, "address"),
            mask: Str(p, "mask"),
            gateway: OptStr(p, "gateway"),
            overwriteIfDuplicate: false);
        var netObj = BuildNetworkStateObject();
        BroadcastEvent("net.updated", netObj);
        return new { preset, network = netObj };
    }

    private object HandleRenamePreset(JsonObject p)
    {
        Settings.RenamePreset(Str(p, "presetId"), Str(p, "name"));
        var netObj = BuildNetworkStateObject();
        BroadcastEvent("net.updated", netObj);
        return netObj;
    }

    private object HandleDeletePreset(JsonObject p)
    {
        var id = Str(p, "presetId");
        Settings.DeletePreset(id);
        var netObj = BuildNetworkStateObject();
        BroadcastEvent("net.updated", netObj);
        return netObj;
    }

    private object HandleMarkRead()
    {
        Settings.Update(d => d.Unread = false);
        UpdateTrayBadge();
        BroadcastEvent("net.updated", BuildNetworkStateObject());
        return new { ok = true };
    }

    private object HandleForceClearLedger()
    {
        Ledger.ForceClearLedger();
        RefreshNetworkCatalog(force: true);
        return BuildNetworkStateObject();
    }

    private object HandlePingAddTargets(JsonObject p)
    {
        var text = Str(p, "text");
        var (added, dupes, rej) = PingTop.AddTargetsFromText(text);
        return new { added, duplicates = dupes, rejected = rej, snapshot = PingTop.GetSnapshot() };
    }

    private async Task<object> HandlePingImportClipboardAsync()
    {
        var text = await RunOnUiThreadAsync(ReadClipboardBestText);
        if (string.IsNullOrWhiteSpace(text))
            return new { added = 0, duplicates = 0, rejected = 0, message = "剪贴板中没有目标文本。请先复制 IP、主机名或 CIDR。" };

        var (added, dupes, rej) = PingTop.AddTargetsFromText(text);
        return new { added, duplicates = dupes, rejected = rej, snapshot = PingTop.GetSnapshot() };
    }

    private object HandlePingSetHostsChecked(JsonObject p)
    {
        var ids = p["ids"]?.AsArray().Select(x => x?.GetValue<string>() ?? "").Where(x => !string.IsNullOrEmpty(x)).ToList() ?? [];
        PingTop.SetHostsChecked(ids, Bool(p, "checked"));
        return new { ok = true };
    }

    private object HandlePingUpdateSettings(JsonObject p)
    {
        double? iv = p["probeIntervalSeconds"]?.GetValue<double>();
        int? cap = p["bufferCapacity"]?.GetValue<int>();
        bool hasIface = p.ContainsKey("selectedInterface");
        string? iface = hasIface ? p["selectedInterface"]?.GetValue<string>() : null;
        PingTop.UpdateSettings(iv, cap, iface, updateInterface: hasIface);
        return PingTop.GetSnapshot();
    }

    private object HandlePingSaveGroup(JsonObject p)
    {
        var name = Str(p, "name");
        IReadOnlyList<string>? explicitTargets = null;
        if (p["targets"] is JsonArray arr)
        {
            explicitTargets = arr.Select(x => x?.GetValue<string>() ?? "").Where(x => !string.IsNullOrEmpty(x)).ToList();
        }
        return PingTop.SaveGroup(name, explicitTargets);
    }

    private object HandlePingLoadGroup(JsonObject p)
    {
        var id = Str(p, "id");
        var snap = PingTop.GetSnapshot();
        var grp = snap.Groups.FirstOrDefault(g => g.Id == id)
            ?? throw new InvalidOperationException("未找到指定的目标组。");
        var (added, dupes, rej) = PingTop.AddTargetsFromText(string.Join("\n", grp.Targets));
        return new { added, duplicates = dupes, rejected = rej, group = grp, snapshot = PingTop.GetSnapshot() };
    }

    private async Task<object> HandlePingStartDiscoveryAsync(JsonObject p)
    {
        var cidr = Str(p, "cidr");
        var (discovered, err) = await PingTop.StartCidrDiscoveryAsync(cidr);
        return new { discovered, error = err, snapshot = PingTop.GetSnapshot() };
    }

    private object HandlePingBuildHandover(JsonObject p)
    {
        var ids = p["displayedIds"]?.AsArray().Select(x => x?.GetValue<string>() ?? "").ToList() ?? [];
        var snap = PingTop.GetSnapshot();
        var map = snap.Items.ToDictionary(i => i.Id, StringComparer.Ordinal);
        var displayed = ids.Count > 0
            ? ids.Where(map.ContainsKey).Select(id => map[id]).ToList()
            : snap.Items.ToList();
        return PingHandoverBuilder.Build(
            displayed,
            snap.BaselineDate,
            OptStr(p, "scopeDescription") ?? "全部目标",
            OptStr(p, "filterDescription") ?? "全部");
    }

    private async Task<object> HandlePingExportAsync(JsonObject p)
    {
        var format = Str(p, "format").ToLowerInvariant();
        var ids = p["displayedIds"]?.AsArray().Select(x => x?.GetValue<string>() ?? "").ToList() ?? [];
        var snap = PingTop.GetSnapshot();
        var map = snap.Items.ToDictionary(i => i.Id, StringComparer.Ordinal);
        var displayed = ids.Count > 0 ? ids.Where(map.ContainsKey).Select(id => map[id]).ToList() : snap.Items.ToList();
        var payload = ReportExporter.BuildPingTopPayload(
            displayed, Inventory.CaptureContext(snap.SelectedInterface), snap.SelectedInterface, snap.ProbeIntervalSeconds, snap.BaselineDate);
        return await SaveReportDialogAsync("PingTop-报告", format, payload);
    }

    private object HandleMtrUpdateOptions(JsonObject p)
    {
        bool hasIface = p.ContainsKey("selectedInterface");
        string? iface = hasIface ? p["selectedInterface"]?.GetValue<string>() : null;
        bool? ptr = p.ContainsKey("resolvePtr") ? p["resolvePtr"]?.GetValue<bool>() : null;
        bool hasLimit = p.ContainsKey("roundLimit");
        int? limit = hasLimit ? p["roundLimit"]?.GetValue<int?>() : null;
        Mtr.UpdateOptions(iface, hasIface, ptr, limit, hasLimit);
        return Mtr.GetSnapshot();
    }

    private object HandleMtrStart(JsonObject p)
    {
        var target = Str(p, "target");
        int? limit = p["roundLimit"]?.GetValue<int?>();
        Mtr.Start(target, limit);
        return Mtr.GetSnapshot();
    }

    private async Task<object> HandleMtrCheckClashAsync(JsonObject p)
    {
        await Mtr.CheckClashAsync(Str(p, "domain"));
        return Mtr.GetSnapshot();
    }

    private async Task<object> HandleMtrExportAsync(JsonObject p)
    {
        var snap = Mtr.GetSnapshot();
        var payload = ReportExporter.BuildMtrPayload(snap, Inventory.CaptureContext(snap.SelectedInterface));
        return await SaveReportDialogAsync("MTR-路径报告", Str(p, "format").ToLowerInvariant(), payload);
    }

    private object HandleNmapUpdateInputs(JsonObject p)
    {
        bool hasIface = p.ContainsKey("selectedInterface");
        Nmap.UpdateInputs(
            targetInput: p.ContainsKey("targetInput") ? Str(p, "targetInput") : null,
            presetId: p.ContainsKey("presetId") ? Str(p, "presetId") : null,
            portSpec: p.ContainsKey("portSpec") ? Str(p, "portSpec") : null,
            serviceVersion: p.ContainsKey("serviceVersion") ? Bool(p, "serviceVersion") : null,
            selectedInterface: hasIface ? OptStr(p, "selectedInterface") : null,
            updateInterface: hasIface);
        return Nmap.GetSnapshot();
    }

    private async Task<object> HandleNmapExportAsync(JsonObject p)
    {
        var snap = Nmap.GetSnapshot();
        var payload = ReportExporter.BuildNmapPayload(snap, Inventory.CaptureContext(snap.ResultInterface ?? snap.SelectedInterface));
        return await SaveReportDialogAsync("Nmap-端口报告", Str(p, "format").ToLowerInvariant(), payload);
    }

    private object HandleJointUpdateInputs(JsonObject p)
    {
        bool hasIface = p.ContainsKey("selectedInterface");
        Joint.UpdateInputs(
            target: p.ContainsKey("targetInput") ? Str(p, "targetInput") : null,
            portSpec: p.ContainsKey("portSpec") ? Str(p, "portSpec") : null,
            selectedInterface: hasIface ? OptStr(p, "selectedInterface") : null,
            updateInterface: hasIface);
        return Joint.GetSnapshot();
    }

    private async Task<object> HandleJointExportAsync(JsonObject p)
    {
        var snap = Joint.GetSnapshot();
        var payload = ReportExporter.BuildJointPayload(snap);
        return await SaveReportDialogAsync("综合诊断报告", Str(p, "format").ToLowerInvariant(), payload);
    }

    private object HandleTransfer(JsonObject p)
    {
        var toTab = Str(p, "toTab");
        var target = Str(p, "target").Trim();
        var iface = OptStr(p, "interfaceName");

        if (string.IsNullOrEmpty(target))
            return new { accepted = false, message = "没有可发送的有效目标地址。" };

        // Strip /32 for single-target tabs
        if ((toTab is "mtr" or "joint") && target.EndsWith("/32", StringComparison.Ordinal))
            target = target[..^3];

        if (toTab == "pingTop")
        {
            if ((PingTop.IsMonitoring || PingTop.IsDiscovering || PingTop.Count > 0) &&
                !string.Equals(PingTop.SelectedInterface ?? "", iface ?? "", StringComparison.OrdinalIgnoreCase))
            {
                return new
                {
                    accepted = false,
                    message = $"出接口冲突：批量 Ping 当前使用「{PingTop.SelectedInterface ?? "系统自动选路"}」，与来源接口「{iface ?? "系统自动选路"}」不一致。请先清空批量 Ping 或保持出接口一致。"
                };
            }

            if (PingTop.Count == 0 && !PingTop.IsMonitoring && !PingTop.IsDiscovering)
                PingTop.UpdateSettings(selectedInterface: iface, updateInterface: true);

            PingTop.AddTargetsFromText(target);
            NotifyTabSwitchFromHost(1);
            return new { accepted = true, toTab, message = $"已将目标发送到「批量 Ping」：{target}" };
        }

        if (toTab == "mtr")
        {
            if (Mtr.IsRunning)
                return new { accepted = false, message = "路径追踪正在运行，请结束当前任务后重试。" };
            Mtr.UpdateOptions(selectedInterface: iface, updateInterface: true);
            NotifyTabSwitchFromHost(2);
            BroadcastEvent("transfer.populate", new { tab = "mtr", target, interfaceName = iface });
            return new { accepted = true, toTab, message = $"已填入路径追踪目标：{target}" };
        }

        if (toTab == "nmap")
        {
            if (Nmap.IsRunning)
                return new { accepted = false, message = "端口检测正在运行，请结束当前任务后重试。" };
            Nmap.UpdateInputs(targetInput: target, selectedInterface: iface, updateInterface: true);
            NotifyTabSwitchFromHost(3);
            return new { accepted = true, toTab, message = $"已填入端口检测目标：{target}" };
        }

        if (toTab == "joint")
        {
            if (Joint.IsRunning)
                return new { accepted = false, message = "综合诊断正在运行，请结束当前任务后重试。" };
            Joint.UpdateInputs(target: target, selectedInterface: iface, updateInterface: true);
            NotifyTabSwitchFromHost(4);
            return new { accepted = true, toTab, message = $"已填入综合诊断目标：{target}" };
        }

        return new { accepted = false, message = $"未知的目标页签：{toTab}" };
    }

    private async Task<object> SaveReportDialogAsync(string baseName, string format, DiagnosticReportPayload payload)
    {
        var (ext, filter, content) = format switch
        {
            "json" => ("json", "JSON 报告 (*.json)|*.json", ReportExporter.ToJson(payload)),
            "csv" => ("csv", "CSV 表格 (*.csv)|*.csv", ReportExporter.ToCsv(payload)),
            _ => ("md", "Markdown 报告 (*.md)|*.md", ReportExporter.ToMarkdown(payload))
        };

        var fileName = $"{baseName}-{DateTime.Now:yyyyMMdd-HHmmss}.{ext}";
        return await RunOnUiThreadAsync<object>(() =>
        {
            using var dlg = new SaveFileDialog
            {
                Title = "导出诊断报告",
                FileName = fileName,
                Filter = filter,
                AddExtension = true
            };
            if (dlg.ShowDialog(_dialogOwner()) != DialogResult.OK)
                return new { saved = false };

            // Use UTF-8 with BOM for CSV so Excel on Chinese Windows opens columns cleanly without garbled text
            var enc = format == "csv" ? new UTF8Encoding(encoderShouldEmitUTF8Identifier: true) : new UTF8Encoding(false);
            File.WriteAllText(dlg.FileName, content, enc);
            return new { saved = true, path = dlg.FileName };
        });
    }

    private async Task<object> HandleSaveFileAsync(JsonObject p)
    {
        var title = OptStr(p, "title") ?? "保存文件";
        var defaultName = OptStr(p, "defaultName") ?? "export.txt";
        var filter = OptStr(p, "filter") ?? "文本文件 (*.txt)|*.txt|所有文件 (*.*)|*.*";
        var content = Str(p, "content");
        bool bom = Bool(p, "utf8Bom");

        return await RunOnUiThreadAsync<object>(() =>
        {
            using var dlg = new SaveFileDialog { Title = title, FileName = defaultName, Filter = filter };
            if (dlg.ShowDialog(_dialogOwner()) != DialogResult.OK) return new { saved = false };
            File.WriteAllText(dlg.FileName, content, new UTF8Encoding(bom));
            return new { saved = true, path = dlg.FileName };
        });
    }

    private async Task<object> HandleOpenTextFileAsync(JsonObject p)
    {
        var title = OptStr(p, "title") ?? "导入文本文件";
        var filter = OptStr(p, "filter") ?? "文本与表格 (*.txt;*.csv;*.tsv)|*.txt;*.csv;*.tsv|所有文件 (*.*)|*.*";
        int maxBytes = p["maxBytes"]?.GetValue<int>() ?? PingChecklistMatcher.MaxBytes;

        return await RunOnUiThreadAsync<object>(() =>
        {
            using var dlg = new OpenFileDialog { Title = title, Filter = filter, CheckFileExists = true };
            if (dlg.ShowDialog(_dialogOwner()) != DialogResult.OK) return new { cancelled = true };

            var fi = new FileInfo(dlg.FileName);
            if (fi.Length > maxBytes)
                throw new InvalidOperationException($"文件超过大小限制（最大 {maxBytes / 1024 / 1024} MiB）。");

            var text = File.ReadAllText(dlg.FileName, Encoding.UTF8);
            return new { cancelled = false, fileName = Path.GetFileName(dlg.FileName), text };
        });
    }

    private AdapterService GetAdapterByIdOrSelected(string? id)
    {
        lock (_netSync)
        {
            var targetId = !string.IsNullOrWhiteSpace(id) ? id : _selectedAdapterId;
            return _catalog.FirstOrDefault(a => string.Equals(a.Id, targetId, StringComparison.OrdinalIgnoreCase))
                ?? _catalog.FirstOrDefault()
                ?? throw new InvalidOperationException("当前未检测到可配置 IPv4 的物理或无线网卡。");
        }
    }

    private void UpdateTrayBadge()
    {
        var snap = PingTop.GetSnapshot();
        bool monitoring = snap.Monitoring && !snap.GloballyPaused;
        int abnormal = monitoring ? snap.AbnormalCount : 0;
        bool unread = Settings.Read(d => d.Unread);
        _uiContext.Post(_ => _onTrayBadgeChanged(abnormal, monitoring, unread), null);
    }

    private void BroadcastEvent(string eventName, object payload)
    {
        var json = JsonSerializer.Serialize(new { @event = eventName, data = payload }, SettingsStore.JsonOptions);
        Action<string>[] targets;
        lock (_subLock) targets = _subscribers.ToArray();
        foreach (var send in targets)
        {
            try { send(json); } catch { }
        }
    }

    private Task<T> RunOnUiThreadAsync<T>(Func<T> func)
    {
        var tcs = new TaskCompletionSource<T>();
        _uiContext.Post(_ =>
        {
            try { tcs.SetResult(func()); }
            catch (Exception ex) { tcs.SetException(ex); }
        }, null);
        return tcs.Task;
    }

    private static string ReadClipboardBestText()
    {
        try
        {
            if (Clipboard.ContainsText(TextDataFormat.UnicodeText))
                return Clipboard.GetText(TextDataFormat.UnicodeText);
            if (Clipboard.ContainsText(TextDataFormat.Text))
                return Clipboard.GetText(TextDataFormat.Text);
        }
        catch { }
        return "";
    }

    private static object RunVoid(Action action) { action(); return new { ok = true }; }
    private static string Str(JsonObject obj, string key) => obj[key]?.GetValue<string>() ?? "";
    private static string? OptStr(JsonObject obj, string key) => obj.TryGetPropertyValue(key, out var v) && v is not null ? v.GetValue<string>() : null;
    private static bool Bool(JsonObject obj, string key) => obj[key]?.GetValue<bool>() ?? false;
    private static string MakeError(string id, string error) =>
        JsonSerializer.Serialize(new { id, ok = false, error }, SettingsStore.JsonOptions);

    public void Dispose()
    {
        _pingBroadcastTimer.Dispose();
        Monitor.CancelObservation();
        PingTop.Dispose();
        Mtr.Dispose();
        Nmap.Dispose();
        Joint.Dispose();
        ProcessRegistry.Shared.TerminateAll();
    }
}
