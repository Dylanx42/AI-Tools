using WinNetworkWorkbench.Core.Models;

namespace WinNetworkWorkbench.Core.Services;

/// <summary>
/// Allows at most 1 outstanding OS read per gate with bounded timeout fallback,
/// matching macOS ReadGate concurrency semantics.
/// </summary>
public sealed class ReadGate<T>
{
    private readonly SemaphoreSlim _sem = new(1, 1);

    public async Task<T> RunAsync(Func<T> readOperation, T fallback, TimeSpan? timeout = null)
    {
        var limit = timeout ?? TimeSpan.FromMilliseconds(1500);
        if (!await _sem.WaitAsync(0))
            return fallback;

        try
        {
            var work = Task.Run(readOperation);
            var winner = await Task.WhenAny(work, Task.Delay(limit));
            if (winner == work) return await work;
            return fallback;
        }
        catch
        {
            return fallback;
        }
        finally
        {
            _sem.Release();
        }
    }
}

public sealed class SwitchMonitor
{
    private readonly IAdapterInventory _inventory;
    private readonly SettingsStore _settings;
    private readonly RouteLedger _ledger;
    private readonly IPrivilegedChangeExecutor _executor;
    private readonly ReadGate<DefaultExit> _routeGate = new();
    private readonly ReadGate<InterfaceRuntime> _runtimeGate = new();

    private CancellationTokenSource? _observeCts;
    private SwitchPlan? _activePlan;

    public SwitchReport? Report { get; private set; }
    public bool IsBusy => Report is not null && Report.Phase.IsBusy();

    public event Action<SwitchReport>? ReportChanged;

    public SwitchMonitor(
        IAdapterInventory inventory,
        SettingsStore settings,
        RouteLedger ledger,
        IPrivilegedChangeExecutor executor)
    {
        _inventory = inventory;
        _settings = settings;
        _ledger = ledger;
        _executor = executor;
    }

    public SwitchReport Prepare(SwitchPlan plan)
    {
        CancelObservation();
        _activePlan = plan;
        var now = DateTimeOffset.Now;
        var report = new SwitchReport(
            OperationId: plan.OperationId,
            Title: plan.Title,
            Phase: OperationPhase.Draft,
            Summary: plan.IsProbe
                ? "仅验证系统管理员授权（UAC），不会修改任何网卡 IP 或路由。"
                : $"准备对「{plan.Service.DisplayName}」应用变更，请核对目标参数后确认授权。",
            Service: plan.Service,
            OriginalConfig: plan.Service.Config,
            TargetConfig: plan.Target,
            RouteAction: plan.RouteAction,
            IsProbe: plan.IsProbe,
            IsRestore: plan.IsRestore,
            DefaultExitBefore: null,
            DefaultExitAfter: null,
            ObservedRuntime: null,
            Observing: false,
            Events: [new OperationEvent(now, "生成预览", plan.Title)],
            CreatedAt: now,
            UpdatedAt: now);

        SetReport(report);
        return report;
    }

    public void CancelDraft()
    {
        if (Report?.Phase == OperationPhase.Draft)
        {
            _activePlan = null;
            Report = null;
        }
    }

    public async Task<SwitchReport> SubmitAsync(bool confirmedWiFi, CancellationToken ct = default)
    {
        if (_activePlan is null || Report is null || Report.Phase != OperationPhase.Draft)
            throw new InvalidOperationException("当前没有可提交的预览方案。");

        var plan = _activePlan;
        if (plan.NeedsWiFiConfirmation && !confirmedWiFi)
            throw new InvalidOperationException("修改 Wi-Fi 配置前必须进行二次确认。");

        if (plan.RouteAction.NeedsPrivilege && plan.Service.IsWiFi)
            throw new InvalidOperationException("临时路由仅支持有线维护接口。");

        var events = new List<OperationEvent>(Report.Events);
        var defaultBefore = await _routeGate.RunAsync(
            () => _inventory.ReadDefaultExit(),
            DefaultExit.Unknown("默认出口读取超时"));
        events.Add(new OperationEvent(DateTimeOffset.Now, "请求系统授权", $"变更前默认出口：{defaultBefore.DisplayLabel}"));

        SetReport(Report with
        {
            Phase = OperationPhase.Authorizing,
            Summary = "请在系统 UAC 弹窗中确认授权…",
            DefaultExitBefore = defaultBefore,
            Events = events.ToList(),
            UpdatedAt = DateTimeOffset.Now
        });

        // Write crash-recovery pending journal before writing
        bool trackRecovery = !plan.IsProbe && !plan.Target.ValueEquals(plan.Service.Config);
        if (trackRecovery)
        {
            _settings.Update(d => d.PendingRecovery = new PendingRecoveryRecord(
                plan.Service.RecoveryKey,
                plan.Service.DisplayName,
                plan.Service.Config,
                plan.Target,
                DateTimeOffset.Now));
        }

        SetReport(Report with
        {
            Phase = OperationPhase.Writing,
            Summary = plan.IsProbe ? "正在验证管理员授权…" : "正在写入 IPv4 配置与路由并回读…",
            UpdatedAt = DateTimeOffset.Now
        });

        var req = new ElevatedApplyRequest(
            OperationId: plan.OperationId,
            IsProbe: plan.IsProbe,
            ConfirmedWiFi: confirmedWiFi,
            StorageDirectory: _settings.StorageDirectory,
            ExpectedService: plan.Service,
            TargetConfig: plan.Target,
            RouteAction: plan.RouteAction);

        var res = await _executor.ExecuteAsync(req, ct);

        // Clear crash-recovery journal on terminal phase
        if (trackRecovery)
        {
            _settings.Update(d =>
            {
                d.PendingRecovery = null;
                if (res.Phase is OperationPhase.Verified or OperationPhase.Uncertain or OperationPhase.Partial && res.IPv4Changed)
                {
                    d.PreviousIPv4Configurations[plan.Service.RecoveryKey] = plan.Service.Config;
                }
            });
        }

        // Save optional preset if requested and verified
        if (res.Phase == OperationPhase.Verified &&
            !string.IsNullOrWhiteSpace(plan.SavePresetName) &&
            plan.Target.IsManual)
        {
            _settings.SavePreset(
                serviceId: plan.Service.Id,
                serviceRecoveryKey: plan.Service.RecoveryKey,
                rawName: plan.SavePresetName,
                address: plan.Target.Address,
                mask: plan.Target.SubnetMask,
                gateway: plan.Target.Gateway,
                overwriteIfDuplicate: true);
        }

        events.AddRange(res.Events);
        var terminal = Report with
        {
            Phase = res.Phase,
            Summary = res.Summary,
            DefaultExitBefore = res.DefaultExitBefore ?? defaultBefore,
            DefaultExitAfter = res.DefaultExitAfter,
            Observing = !plan.IsProbe && res.Phase is OperationPhase.Verified or OperationPhase.Partial or OperationPhase.Uncertain,
            Events = events.ToList(),
            UpdatedAt = DateTimeOffset.Now
        };
        SetReport(terminal);
        PersistSnapshot(terminal);

        if (terminal.Observing)
        {
            StartPostWriteObservation(terminal);
        }

        return terminal;
    }

    public void CancelObservation()
    {
        try
        {
            _observeCts?.Cancel();
            _observeCts?.Dispose();
        }
        catch { }
        _observeCts = null;
    }

    private void StartPostWriteObservation(SwitchReport initial)
    {
        CancelObservation();
        var cts = new CancellationTokenSource();
        _observeCts = cts;

        _ = Task.Run(async () =>
        {
            const int totalTicks = 6; // 12 seconds total, every 2s
            for (int tick = 1; tick <= totalTicks; tick++)
            {
                try
                {
                    await Task.Delay(TimeSpan.FromSeconds(2), cts.Token);
                }
                catch (OperationCanceledException)
                {
                    return;
                }

                bool finalTick = tick == totalTicks;
                var runtime = await _runtimeGate.RunAsync(
                    () => _inventory.ObserveRuntime(initial.Service, finalTick),
                    InterfaceRuntime.Unknown("运行态读取超时"));
                var exit = await _routeGate.RunAsync(
                    () => _inventory.ReadDefaultExit(),
                    DefaultExit.Unknown("默认出口读取超时"));

                if (Report is null || Report.OperationId != initial.OperationId) return;

                var updatedEvents = new List<OperationEvent>(Report.Events);
                if (finalTick || runtime.Kind == InterfaceRuntimeKind.Ready)
                {
                    updatedEvents.Add(new OperationEvent(
                        DateTimeOffset.Now,
                        finalTick ? "观察窗口结束" : "接口已就绪",
                        $"{runtime.Text} · 默认出口：{exit.DisplayLabel}"));
                }

                bool done = finalTick || runtime.Kind == InterfaceRuntimeKind.Ready;
                var next = Report with
                {
                    ObservedRuntime = runtime,
                    DefaultExitAfter = exit,
                    Observing = !done,
                    Events = updatedEvents,
                    UpdatedAt = DateTimeOffset.Now
                };
                SetReport(next);
                PersistSnapshot(next);

                if (done) return;
            }
        });
    }

    private void SetReport(SwitchReport report)
    {
        Report = report;
        ReportChanged?.Invoke(report);
    }

    private void PersistSnapshot(SwitchReport report)
    {
        string? routeSummary = report.RouteAction.Kind switch
        {
            RouteActionKind.Add when report.RouteAction.AddIntent is not null =>
                $"添加 {report.RouteAction.AddIntent.Prefix} -> {report.RouteAction.AddIntent.Gateway}",
            RouteActionKind.Remove when report.RouteAction.RemoveRoute is not null =>
                $"撤销 {report.RouteAction.RemoveRoute.Intent.Prefix} -> {report.RouteAction.RemoveRoute.Intent.Gateway}",
            _ => null
        };

        var snap = new OperationSnapshot(
            OperationId: report.OperationId,
            Title: report.Title,
            Phase: report.Phase,
            Summary: report.Summary,
            ServiceId: report.Service.Id,
            ServiceName: report.Service.DisplayName,
            HardwareAddress: report.Service.HardwareAddress,
            IsWiFi: report.Service.IsWiFi,
            OriginalConfig: report.OriginalConfig,
            TargetConfig: report.TargetConfig,
            RouteSummary: routeSummary,
            RouteDestination: report.RouteAction.AddIntent?.Prefix.ToCidrString()
                ?? report.RouteAction.RemoveRoute?.Intent.Prefix.ToCidrString(),
            RouteGateway: report.RouteAction.AddIntent?.Gateway
                ?? report.RouteAction.RemoveRoute?.Intent.Gateway,
            DefaultExitSummary: (report.DefaultExitAfter ?? report.DefaultExitBefore)?.DisplayLabel,
            RuntimeSummary: report.ObservedRuntime?.Text,
            Events: report.Events,
            UpdatedAt: report.UpdatedAt);

        _settings.Update(d =>
        {
            d.LastOperation = snap;
            d.Unread = true;
        });
    }
}
