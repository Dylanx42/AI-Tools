(() => {
  const local = {
    screen: 'editor', // 'editor' | 'operation' | 'history'
    mode: 'manual',
    address: '',
    mask: '255.255.255.0',
    gateway: '',
    savePresetName: '',
    routeDest: '',
    routeGw: '',
    lastSyncedAdapterId: null,
    detailsOpen: false,
    sendMenuOpen: false,
    formError: ''
  };

  function getSelected(net) {
    const list = net?.adapters || [];
    return list.find(a => a.id === net.selectedAdapterId) || list[0] || null;
  }

  function syncFormFromAdapter(adapter, force = false) {
    if (!adapter) return;
    if (!force && local.lastSyncedAdapterId === adapter.id) return;
    local.lastSyncedAdapterId = adapter.id;
    const cfg = adapter.config || {};
    const cur = adapter.current || {};
    local.mode = cfg.configMethod === 'DHCP' ? 'dhcp' : 'manual';
    local.address = cfg.address || cur.address || '';
    local.mask = cfg.subnetMask || cur.subnetMask || '255.255.255.0';
    local.gateway = cfg.configMethod === 'Manual' ? (cfg.gateway || '') : (cur.gateway || '');
    local.savePresetName = '';
    local.routeDest = '';
    local.routeGw = '';
    local.formError = '';
  }

  function exitLabel(exit) {
    if (!exit) return '—';
    if (exit.kind === 'absent') return '无 IPv4 默认出口';
    if (exit.kind === 'unknown') return `未知（${exit.reason || '待核对'}）`;
    if (exit.isTunnel) return `隧道（${exit.interfaceAlias}）`;
    return exit.isWiFi ? `无线（${exit.interfaceAlias}）` : `有线（${exit.interfaceAlias}）`;
  }

  function phasePill(phase) {
    const map = {
      draft: ['方案预览', 'accent-soft'],
      authorizing: ['等待系统授权', 'warning-soft'],
      writing: ['正在写入配置', 'warning-soft'],
      verified: ['已验证生效', 'healthy-soft'],
      failed: ['操作失败', 'failure-soft'],
      cancelled: ['已取消', ''],
      partial: ['部分生效', 'warning-soft'],
      uncertain: ['结果待核对', 'warning-soft']
    };
    const [text, cls] = map[phase] || [phase, ''];
    return `<span class="pill ${cls}">${text}</span>`;
  }

  function render() {
    const root = document.getElementById('pane-network');
    const net = WB.state.net;
    if (!net) {
      root.innerHTML = '<div class="ping-empty-wrap muted">正在枚举本机网卡…</div>';
      return;
    }

    const adapters = net.adapters || [];
    const selected = getSelected(net);
    syncFormFromAdapter(selected);

    if (net.report && local.screen === 'editor') {
      local.screen = 'operation';
    } else if (!net.report && local.screen === 'operation') {
      local.screen = 'editor';
    }

    const presets = (net.presets || []).filter(p => selected && p.serviceId === selected.id);
    const owned = net.ownedRoute;
    const canRestore = selected && net.canRestoreMap && net.canRestoreMap[selected.id];
    const hasOwnedOnSelected = selected && !selected.isWiFi && owned && owned.serviceKey?.toLowerCase() === selected.id?.toLowerCase();

    const runningIp = selected && selected.linkActive && selected.current?.address && selected.current.address !== '0.0.0.0'
      ? selected.current.address : null;
    const displayMask = selected ? ((runningIp ? selected.current?.subnetMask : selected.config?.subnetMask) || '—') : '—';
    const displayGw = selected ? ((runningIp ? selected.current?.gateway : selected.config?.gateway) || '无网关') : '—';
    const pendingStatic = selected && selected.config?.configMethod === 'Manual' && selected.config?.address && selected.config.address !== runningIp
      ? selected.config : null;

    // Candidate target for "发送到"
    const transferTarget =
      (local.routeDest.trim()) ||
      (local.gateway.trim()) ||
      (local.routeGw.trim()) ||
      (selected?.current?.gateway) ||
      (selected?.config?.gateway) ||
      (runningIp) || '';

    const activeReport = local.screen === 'operation' ? net.report : null;
    const historySnap = local.screen === 'history' ? net.lastOperation : null;

    root.innerHTML = `
      <div class="net-layout">
        <aside class="net-sidebar">
          <div>
            <div class="sidebar-section-title">
              <span>网络接口</span>
              <span class="tiny">${adapters.length}</span>
            </div>
            <div class="col gap4">
              ${adapters.length === 0 ? '<div class="muted small" style="padding:6px">未检测到可配置网卡</div>' : adapters.map(a => {
                const isSel = selected && a.id === selected.id;
                const ipText = a.linkActive && a.current?.address ? a.current.address : (a.config?.configMethod === 'Manual' && a.config?.address ? `${a.config.address} (离线)` : '未连接');
                const tag = a.isWiFi ? 'Wi-Fi' : a.usbProduct ? 'USB' : '有线';
                return `
                  <div class="nic-row ${isSel ? 'active' : ''}" data-sel-nic="${WB.esc(a.id)}">
                    <span class="dot-sq" style="background:${a.linkActive ? 'var(--healthy)' : 'var(--muted)'}"></span>
                    <div class="grow col" style="min-width:0">
                      <div class="row gap4">
                        <span class="strong truncate" style="font-size:12.5px">${WB.esc(a.customAlias || a.name)}</span>
                        <span class="tiny muted">${tag}</span>
                      </div>
                      <span class="mono tiny muted truncate">${WB.esc(ipText)}</span>
                    </div>
                    <button class="btn icon-only tiny nic-more" data-nic-menu="${WB.esc(a.id)}" title="重命名 / 操作">…</button>
                  </div>`;
              }).join('')}
            </div>
          </div>

          <div>
            <div class="sidebar-section-title">
              <span>预设</span>
              <button class="btn ghost tiny" id="net-new-plan">新建方案</button>
            </div>
            <div class="col gap4">
              ${presets.length === 0
                ? '<div class="muted tiny" style="padding:4px 8px">暂无已保存预设</div>'
                : presets.map(p => `
                  <div class="sidebar-btn" data-use-preset="${WB.esc(p.id)}" title="${WB.esc(p.address)} / ${WB.esc(p.mask)}${p.router ? ' · 网关 ' + WB.esc(p.router) : '（无网关）'}">
                    <span class="truncate grow">${WB.esc(p.name)}</span>
                    <span class="mono tiny muted">${WB.esc(p.address)}</span>
                    <button class="btn icon-only tiny preset-more" data-preset-menu="${WB.esc(p.id)}" title="重命名 / 删除">…</button>
                  </div>`).join('')}
            </div>
          </div>

          <div>
            <div class="sidebar-section-title"><span>历史与恢复</span></div>
            <div class="col gap4">
              <button class="sidebar-btn ${local.screen === 'history' ? 'active' : ''}" id="net-show-history" ${!net.lastOperation ? 'disabled' : ''}>
                <span>最近一次结果</span>
                ${net.unread ? '<span class="dot accent"></span>' : ''}
              </button>
              <button class="sidebar-btn" id="net-restore-prev" ${!canRestore ? 'disabled' : ''}>
                <span>恢复上次配置</span>
              </button>
              ${hasOwnedOnSelected ? `
                <button class="sidebar-btn" id="net-undo-route">
                  <span class="warning">撤销受管路由</span>
                  <span class="mono tiny">${WB.esc(owned.intent.prefix.toString?.() || '')}</span>
                </button>` : ''}
            </div>
          </div>
        </aside>

        <div class="net-main-wrap">
          <div class="net-main-scroll">
            <div class="net-main-inner">
              ${selected ? `
                <div class="card">
                  <div class="space-between wrap">
                    <div class="row gap8" style="min-width:0">
                      <span class="dot-sq" style="background:${selected.linkActive ? 'var(--healthy)' : 'var(--muted)'}"></span>
                      <span style="font-size:16px;font-weight:600" class="truncate">${WB.esc(selected.customAlias || selected.name)}</span>
                      <span class="mono tiny muted">${WB.esc(selected.hardwareAddress || '')}</span>
                      <span class="pill ${selected.config?.configMethod === 'Manual' ? 'accent-soft' : ''}">
                        ${selected.config?.configMethod === 'Manual' ? '手动' : 'DHCP'}
                      </span>
                    </div>
                    <div class="row gap6">
                      <button class="btn lined small" id="net-refresh">${WB.WB_ICONS ? '' : ''}${window.WB_ICONS.svg('refresh', 13)} 刷新</button>
                      <button class="btn lined small" id="net-copy-params">${window.WB_ICONS.svg('copy', 13)} 复制参数</button>
                      <div class="popover-anchor">
                        <button class="btn lined small" id="net-send-btn" ${!transferTarget ? 'disabled' : ''}>${window.WB_ICONS.svg('send', 13)} 发送到 ▾</button>
                        ${local.sendMenuOpen ? `
                          <div class="popover-menu right">
                            <div class="menu-section">发送目标：${WB.esc(transferTarget)}</div>
                            <button class="menu-item" data-net-send="pingTop">批量 Ping</button>
                            <button class="menu-item" data-net-send="mtr">路径追踪</button>
                            <button class="menu-item" data-net-send="nmap">端口检测</button>
                            <button class="menu-item" data-net-send="joint">综合诊断</button>
                          </div>` : ''}
                      </div>
                    </div>
                  </div>

                  <div class="net-metrics-grid">
                    <div>
                      <div class="net-metric-label">运行 IPv4</div>
                      <div class="net-metric-val mono">${WB.esc(runningIp || '未获取 / 离线')}</div>
                    </div>
                    <div>
                      <div class="net-metric-label">子网掩码</div>
                      <div class="net-metric-val mono">${WB.esc(displayMask)}</div>
                    </div>
                    <div>
                      <div class="net-metric-label">默认网关</div>
                      <div class="net-metric-val mono">${WB.esc(displayGw)}</div>
                    </div>
                    <div>
                      <div class="net-metric-label">默认出口与受管路由</div>
                      <div class="net-metric-val" style="font-size:13px">${WB.esc(exitLabel(net.defaultExit))}</div>
                      ${owned ? `<div class="tiny accent mono">受管路由：${WB.esc(formatPrefix(owned.intent.prefix))} → ${WB.esc(owned.intent.gateway)}</div>` : ''}
                    </div>
                  </div>

                  ${pendingStatic ? `
                    <div class="banner warning" style="margin-top:12px">
                      <span>已配置静态 IPv4（链路断开或未生效）：<b class="mono">${WB.esc(pendingStatic.address)} / ${WB.esc(pendingStatic.subnetMask)}</b>${pendingStatic.gateway ? ` 网关 ${WB.esc(pendingStatic.gateway)}` : '（无网关）'}</span>
                      <button class="btn tiny lined" id="net-copy-pending">复制地址</button>
                    </div>` : ''}
                </div>
              ` : '<div class="card muted">未检测到可配置网卡，请点击刷新。</div>'}

              ${local.screen === 'editor' && selected ? renderEditor(selected, owned) : ''}
              ${local.screen === 'operation' && activeReport ? renderOperation(activeReport) : ''}
              ${local.screen === 'history' && historySnap ? renderHistory(historySnap) : ''}

              <div class="card">
                <button class="btn ghost small full-width space-between" id="net-toggle-details" style="padding:0 4px">
                  <span class="strong">详细信息与高级操作</span>
                  <span class="muted">${local.detailsOpen ? '收起 ▲' : '展开 ▾'}</span>
                </button>
                ${local.detailsOpen ? `
                  <div class="col gap8" style="margin-top:10px;padding-top:10px;border-top:1px solid var(--line);font-size:12px">
                    <div><span class="muted">应用版本：</span><span class="mono">${WB.esc(WB.state.app?.version)}</span>　<span class="muted">当前权限：</span>${WB.state.app?.isAdmin ? '管理员' : '普通用户（写入时按需触发 UAC）'}</div>
                    <div><span class="muted">配置目录：</span><span class="mono selectable">${WB.esc(WB.state.app?.storageDirectory)}</span></div>
                    ${selected ? `<div><span class="muted">硬件描述：</span>${WB.esc(selected.description)}${selected.usbProduct ? ` · USB：${WB.esc(selected.usbProduct)}` : ''}</div>` : ''}
                    <div><span class="muted">路由账本：</span>${owned ? `<span class="mono">${WB.esc(formatPrefix(owned.intent.prefix))} → ${WB.esc(owned.intent.gateway)}（Metric ${owned.assignedMetric}，${owned.confirmed ? '已核对指纹' : '待人工核对'}）</span>` : '空'}</div>
                    <div class="row gap8 wrap" style="margin-top:4px">
                      <button class="btn lined small" id="net-auth-probe">仅验证系统授权…</button>
                      ${presets.length > 0 ? `<button class="btn lined small danger" id="net-del-preset-btn">删除预设…</button>` : ''}
                      ${owned && !owned.confirmed ? `<button class="btn lined small danger" id="net-clear-ledger">人工核对后清理异常账本…</button>` : ''}
                    </div>
                  </div>` : ''}
              </div>
            </div>
          </div>

          ${local.screen === 'operation' && activeReport ? renderReviewBar(activeReport) : ''}
        </div>
      </div>
    `;

    bindEvents(selected, transferTarget, presets, activeReport);
  }

  function formatPrefix(p) {
    if (!p) return '';
    if (typeof p === 'string') return p;
    const n = p.network >>> 0;
    return `${(n >>> 24) & 255}.${(n >>> 16) & 255}.${(n >>> 8) & 255}.${n & 255}/${p.bits}`;
  }

  function renderEditor(selected, owned) {
    return `
      <div class="card elevated col gap12">
        <div class="space-between">
          <div class="card-title" style="margin:0">IPv4 配置</div>
          <div class="mode-capsule" role="radiogroup">
            <button class="${local.mode === 'manual' ? 'active' : ''}" data-net-mode="manual">手动</button>
            <button class="${local.mode === 'dhcp' ? 'active' : ''}" data-net-mode="dhcp">DHCP</button>
          </div>
        </div>

        ${selected.isWiFi ? `
          <div class="banner warning">
            <span>无线网卡提示：修改 Wi-Fi IPv4 可能中断当前联网，提交前将进行二次确认；临时路由仅支持有线维护接口。</span>
          </div>` : ''}

        ${local.mode === 'manual' ? `
          <div class="form-grid-2">
            <div class="field-group">
              <label>IP 地址</label>
              <input class="input mono" id="f-ip" value="${WB.esc(local.address)}" placeholder="例如 192.168.10.20">
            </div>
            <div class="field-group">
              <label>子网掩码</label>
              <input class="input mono" id="f-mask" value="${WB.esc(local.mask)}" placeholder="例如 255.255.255.0">
            </div>
            <div class="field-group">
              <label>网关（可选，留空表示无网关）</label>
              <input class="input mono" id="f-gw" value="${WB.esc(local.gateway)}" placeholder="留空表示无网关">
            </div>
            <div class="field-group">
              <label>保存为预设（可选）</label>
              <input class="input" id="f-preset" value="${WB.esc(local.savePresetName)}" placeholder="输入名称，可仅保存或随变更生效">
            </div>
          </div>` : `
          <div class="muted small">选择 DHCP 后将清除该网卡的静态 IPv4 参数，改为自动获取 IP 地址与网关。</div>`}
      </div>

      ${!selected.isWiFi ? `
        <div class="card elevated col gap10">
          <div class="space-between">
            <div class="card-title" style="margin:0">临时路由（仅限有线维护接口 · 每次最多 1 条）</div>
            ${owned ? '<span class="pill warning-soft">已有受管路由，请先撤销</span>' : '<span class="tiny muted">可选，禁止 /0 与 VPN 重叠网段</span>'}
          </div>
          <div class="form-grid-2">
            <div class="field-group">
              <label>目的 IPv4 或 CIDR</label>
              <input class="input mono" id="f-rdest" value="${WB.esc(local.routeDest)}" placeholder="例如 10.20.0.0/16 或 10.20.1.5" ${owned ? 'disabled' : ''}>
            </div>
            <div class="field-group">
              <label>下一跳（必须属于本网卡直连子网）</label>
              <input class="input mono" id="f-rgw" value="${WB.esc(local.routeGw)}" placeholder="例如 192.168.10.1" ${owned ? 'disabled' : ''}>
            </div>
          </div>
        </div>` : ''}

      ${local.formError ? `<div class="banner error"><span>${WB.esc(local.formError)}</span></div>` : ''}

      <div class="space-between wrap">
        <span class="muted small">${local.mode === 'manual' ? '可先点「仅保存为预设」存档（不改动网卡），或点「预览方案」核对后授权。' : '点「预览方案」核对原配置与目标配置后再触发 UAC 授权。'}</span>
        <div class="row gap8">
          ${local.mode === 'manual' ? '<button class="btn lined" id="net-save-preset-only">仅保存为预设</button>' : ''}
          <button class="btn primary" id="net-preview-btn">预览方案</button>
        </div>
      </div>
    `;
  }

  function renderOperation(rep) {
    const routeDesc = rep.routeAction?.kind === 'add' && rep.routeAction.addIntent
      ? `添加 ${formatPrefix(rep.routeAction.addIntent.prefix)} → ${rep.routeAction.addIntent.gateway}`
      : rep.routeAction?.kind === 'remove' && rep.routeAction.removeRoute
        ? `撤销 ${formatPrefix(rep.routeAction.removeRoute.intent.prefix)} → ${rep.routeAction.removeRoute.intent.gateway}`
        : '无临时路由变更';

    return `
      <div class="card elevated col gap10">
        <div class="space-between">
          <div class="row gap8">
            <span class="card-title" style="margin:0">${WB.esc(rep.title)}</span>
            ${phasePill(rep.phase)}
            ${rep.observing ? '<span class="pill accent-soft">12s 写后状态观察中…</span>' : ''}
          </div>
          <span class="tiny muted mono">${WB.formatTime(rep.updatedAt)}</span>
        </div>
        <div class="small">${WB.esc(rep.summary)}</div>
        <div class="form-grid-2" style="padding-top:8px;border-top:1px solid var(--line)">
          <div>
            <div class="tiny muted">原配置</div>
            <div class="mono small">${WB.esc(formatCfg(rep.originalConfig))}</div>
          </div>
          <div>
            <div class="tiny muted">目标配置</div>
            <div class="mono small strong">${WB.esc(formatCfg(rep.targetConfig))}</div>
          </div>
          <div>
            <div class="tiny muted">临时路由</div>
            <div class="mono small">${WB.esc(routeDesc)}</div>
          </div>
          <div>
            <div class="tiny muted">观察运行态 / 默认出口</div>
            <div class="small">${WB.esc(rep.observedRuntime?.text || '—')} · ${WB.esc(exitLabel(rep.defaultExitAfter || rep.defaultExitBefore))}</div>
          </div>
        </div>
      </div>

      ${rep.events && rep.events.length > 0 ? `
        <div class="card col gap8">
          <div class="card-title" style="margin:0">操作时间线</div>
          <div class="timeline-list">
            ${rep.events.map(ev => `
              <div class="timeline-item">
                <span class="mono tiny muted">${WB.formatTime(ev.timestamp)}</span>
                <span class="strong">${WB.esc(ev.title)}</span>
                <span class="muted">${WB.esc(ev.detail)}</span>
              </div>`).join('')}
          </div>
        </div>` : ''}
    `;
  }

  function renderHistory(snap) {
    return `
      <div class="card elevated col gap10">
        <div class="space-between">
          <div class="row gap8">
            <span class="card-title" style="margin:0">最近一次结果 · ${WB.esc(snap.title)}</span>
            ${phasePill(snap.phase)}
          </div>
          <button class="btn lined small" id="net-back-editor">返回新建方案</button>
        </div>
        <div class="small">${WB.esc(snap.summary)}</div>
        <div class="form-grid-2" style="padding-top:8px;border-top:1px solid var(--line)">
          <div><div class="tiny muted">网卡</div><div class="small">${WB.esc(snap.serviceName)} (${WB.esc(snap.hardwareAddress)})</div></div>
          <div><div class="tiny muted">时间</div><div class="mono small">${WB.formatDateTime(snap.updatedAt)}</div></div>
          <div><div class="tiny muted">原配置</div><div class="mono small">${WB.esc(formatCfg(snap.originalConfig))}</div></div>
          <div><div class="tiny muted">目标配置</div><div class="mono small">${WB.esc(formatCfg(snap.targetConfig))}</div></div>
          ${snap.routeSummary ? `<div><div class="tiny muted">临时路由</div><div class="mono small">${WB.esc(snap.routeSummary)}</div></div>` : ''}
          <div><div class="tiny muted">默认出口 / 运行态</div><div class="small">${WB.esc(snap.defaultExitSummary || '—')} · ${WB.esc(snap.runtimeSummary || '—')}</div></div>
        </div>
        ${snap.events?.length ? `
          <div class="timeline-list" style="padding-top:8px;border-top:1px solid var(--line)">
            ${snap.events.map(ev => `
              <div class="timeline-item">
                <span class="mono tiny muted">${WB.formatTime(ev.timestamp)}</span>
                <span class="strong">${WB.esc(ev.title)}</span>
                <span class="muted">${WB.esc(ev.detail)}</span>
              </div>`).join('')}
          </div>` : ''}
      </div>
    `;
  }

  function renderReviewBar(rep) {
    const busy = rep.phase === 'authorizing' || rep.phase === 'writing';
    if (rep.phase === 'draft') {
      return `
        <div class="net-review-bar">
          <div class="net-review-bar-inner">
            <div class="row gap8">
              ${!rep.isProbe && !rep.isRestore ? '<button class="btn lined" id="net-adjust">调整方案</button>' : ''}
              <button class="btn ghost" id="net-cancel-draft">取消方案</button>
            </div>
            <button class="btn primary" id="net-commit">${rep.isProbe ? '验证系统授权' : '确认并授权'}</button>
          </div>
        </div>`;
    }
    return `
      <div class="net-review-bar">
        <div class="net-review-bar-inner">
          <span class="small muted">${busy ? '正在执行系统授权与回读，请勿关闭窗口…' : '操作已完成，可刷新状态或返回新建方案。'}</span>
          <div class="row gap8">
            <button class="btn primary" id="net-done-new" ${busy ? 'disabled' : ''}>新建方案</button>
          </div>
        </div>
      </div>`;
  }

  function formatCfg(c) {
    if (!c) return '—';
    if (c.configMethod === 'DHCP') return 'DHCP（自动获取）';
    return `${c.address || '—'} / ${c.subnetMask || '—'}${c.gateway ? ' · 网关 ' + c.gateway : '（无网关）'}`;
  }

  function bindEvents(selected, transferTarget, presets, activeReport) {
    const root = document.getElementById('pane-network');

    root.querySelectorAll('[data-sel-nic]').forEach(el => {
      el.addEventListener('click', async (e) => {
        if (e.target.closest('[data-nic-menu]')) return;
        await WB.rpc('net.selectAdapter', { id: el.dataset.selNic });
        local.screen = 'editor';
        syncFormFromAdapter(getSelected(WB.state.net), true);
        render();
      });
      el.addEventListener('contextmenu', (e) => {
        e.preventDefault();
        openNicMenu(e.clientX, e.clientY, el.dataset.selNic);
      });
    });

    root.querySelectorAll('[data-nic-menu]').forEach(btn => {
      btn.addEventListener('click', (e) => {
        e.stopPropagation();
        const r = btn.getBoundingClientRect();
        openNicMenu(r.left, r.bottom + 4, btn.dataset.nicMenu);
      });
    });

    function openNicMenu(x, y, nicId) {
      const nic = (WB.state.net?.adapters || []).find(a => a.id === nicId);
      if (!nic) return;
      WB.showContextMenu(x, y, [
        {
          label: '重命名网卡…',
          onClick: async () => {
            const val = await WB.promptModal({
              title: '设置网卡本机别名',
              label: `系统原名：${nic.name}（不会修改 Windows 网络适配器名称）`,
              value: nic.customAlias || '',
              placeholder: '输入便于识别的别名，留空恢复默认'
            });
            if (val !== null) {
              WB.state.net = await WB.rpc('net.setAlias', { id: nic.id, alias: val });
              render();
              WB.toast(val.trim() ? '已更新网卡别名' : '已恢复默认名称');
            }
          }
        },
        {
          label: '恢复默认名称',
          disabled: !nic.customAlias,
          onClick: async () => {
            WB.state.net = await WB.rpc('net.setAlias', { id: nic.id, alias: '' });
            render();
            WB.toast('已恢复默认名称');
          }
        }
      ]);
    }

    root.querySelector('#net-new-plan')?.addEventListener('click', async () => {
      if (WB.state.net?.report?.phase === 'draft') await WB.rpc('net.cancelDraft');
      local.screen = 'editor';
      syncFormFromAdapter(selected, true);
      render();
    });

    root.querySelectorAll('[data-use-preset]').forEach(el => {
      el.addEventListener('click', async (e) => {
        if (e.target.closest('[data-preset-menu]')) return;
        try {
          await WB.rpc('net.preparePreset', { presetId: el.dataset.usePreset });
          local.screen = 'operation';
          render();
        } catch (err) { WB.toast(err.message); }
      });
      el.addEventListener('contextmenu', (e) => {
        e.preventDefault();
        openPresetMenu(e.clientX, e.clientY, el.dataset.usePreset);
      });
    });

    root.querySelectorAll('[data-preset-menu]').forEach(btn => {
      btn.addEventListener('click', (e) => {
        e.stopPropagation();
        const r = btn.getBoundingClientRect();
        openPresetMenu(r.left, r.bottom + 4, btn.dataset.presetMenu);
      });
    });

    function openPresetMenu(x, y, presetId) {
      const preset = (WB.state.net?.presets || []).find(p => p.id === presetId);
      if (!preset) return;
      WB.showContextMenu(x, y, [
        {
          label: '应用此预设（预览方案）',
          onClick: async () => {
            try {
              await WB.rpc('net.preparePreset', { presetId: preset.id });
              local.screen = 'operation';
              render();
            } catch (err) { WB.toast(err.message); }
          }
        },
        {
          label: '载入到表单编辑',
          onClick: async () => {
            if (WB.state.net?.report?.phase === 'draft') await WB.rpc('net.cancelDraft');
            local.screen = 'editor';
            local.mode = 'manual';
            local.address = preset.address || '';
            local.mask = preset.mask || '255.255.255.0';
            local.gateway = preset.router || '';
            local.savePresetName = '';
            local.formError = '';
            render();
            WB.toast(`已将「${preset.name}」参数载入表单`);
          }
        },
        { sep: true },
        {
          label: '重命名预设…',
          onClick: async () => {
            const nextName = await WB.promptModal({
              title: '重命名预设',
              label: '新的预设名称',
              value: preset.name,
              placeholder: '例如：机房维护网段'
            });
            if (nextName !== null && nextName.trim()) {
              try {
                WB.state.net = await WB.rpc('net.renamePreset', { presetId: preset.id, name: nextName.trim() });
                render();
                WB.toast('已重命名预设');
              } catch (err) { WB.toast(err.message); }
            }
          }
        },
        {
          label: '删除预设',
          danger: true,
          onClick: async () => {
            const ok = await WB.confirmModal({
              title: '删除预设',
              message: `确认删除预设「${preset.name}」（${preset.address} / ${preset.mask}）吗？`,
              confirmLabel: '删除',
              danger: true
            });
            if (ok) {
              WB.state.net = await WB.rpc('net.deletePreset', { presetId: preset.id });
              render();
              WB.toast('已删除预设');
            }
          }
        }
      ]);
    }

    root.querySelector('#net-show-history')?.addEventListener('click', () => {
      local.screen = 'history';
      render();
    });
    root.querySelector('#net-back-editor')?.addEventListener('click', () => {
      local.screen = 'editor';
      render();
    });
    root.querySelector('#net-restore-prev')?.addEventListener('click', async () => {
      try {
        await WB.rpc('net.prepareRestore', { adapterId: selected?.id });
        local.screen = 'operation';
        render();
      } catch (e) { WB.toast(e.message); }
    });
    root.querySelector('#net-undo-route')?.addEventListener('click', async () => {
      try {
        await WB.rpc('net.prepareUndoRoute', { adapterId: selected?.id });
        local.screen = 'operation';
        render();
      } catch (e) { WB.toast(e.message); }
    });

    root.querySelector('#net-refresh')?.addEventListener('click', async () => {
      WB.state.net = await WB.rpc('net.refresh');
      syncFormFromAdapter(getSelected(WB.state.net), true);
      render();
      WB.toast('已刷新本机网卡与路由表');
    });

    root.querySelector('#net-copy-params')?.addEventListener('click', () => {
      if (!selected) return;
      const lines = [
        `网卡：${selected.customAlias || selected.name} (${selected.hardwareAddress})`,
        `配置：${formatCfg(selected.config)}`,
        `运行：${selected.linkActive && selected.current?.address ? `${selected.current.address} / ${selected.current.subnetMask} 网关 ${selected.current.gateway || '无'}` : '未连接'}`,
        `默认出口：${exitLabel(WB.state.net?.defaultExit)}`
      ];
      WB.copyText(lines.join('\n'), '当前网卡参数');
    });

    root.querySelector('#net-copy-pending')?.addEventListener('click', () => {
      if (selected?.config?.address) WB.copyText(selected.config.address, '已配置静态 IPv4');
    });

    root.querySelector('#net-send-btn')?.addEventListener('click', (e) => {
      e.stopPropagation();
      local.sendMenuOpen = !local.sendMenuOpen;
      render();
    });

    root.querySelectorAll('[data-net-send]').forEach(btn => {
      btn.addEventListener('click', async () => {
        local.sendMenuOpen = false;
        await WB.sendToTab('network', btn.dataset.netSend, transferTarget, selected?.name || null);
        render();
      });
    });

    root.querySelectorAll('[data-net-mode]').forEach(btn => {
      btn.addEventListener('click', () => {
        local.mode = btn.dataset.netMode;
        local.formError = '';
        render();
      });
    });

    root.querySelector('#f-ip')?.addEventListener('input', e => { local.address = e.target.value; });
    root.querySelector('#f-mask')?.addEventListener('input', e => { local.mask = e.target.value; });
    root.querySelector('#f-gw')?.addEventListener('input', e => { local.gateway = e.target.value; });
    root.querySelector('#f-preset')?.addEventListener('input', e => { local.savePresetName = e.target.value; });
    root.querySelector('#f-rdest')?.addEventListener('input', e => { local.routeDest = e.target.value; });
    root.querySelector('#f-rgw')?.addEventListener('input', e => { local.routeGw = e.target.value; });

    root.querySelector('#net-save-preset-only')?.addEventListener('click', async () => {
      local.formError = '';
      if (!selected) return;
      let presetName = (local.savePresetName || '').trim();
      if (!presetName) {
        const previewCfg = `${local.address.trim() || '未填 IP'} / ${local.mask.trim() || '未填掩码'}${local.gateway.trim() ? ' · 网关 ' + local.gateway.trim() : '（无网关）'}`;
        const entered = await WB.promptModal({
          title: '仅保存为预设',
          label: '预设名称',
          placeholder: '例如：机房维护网段、交换机管理口',
          confirmLabel: '保存预设',
          hint: `不会修改当前网卡，仅保存参数：${previewCfg}`
        });
        if (entered === null) return;
        presetName = entered.trim();
        if (!presetName) {
          WB.toast('请输入预设名称');
          return;
        }
      }
      try {
        const res = await WB.rpc('net.savePreset', {
          adapterId: selected.id,
          name: presetName,
          address: local.address,
          mask: local.mask,
          gateway: local.gateway
        });
        WB.state.net = res.network;
        local.savePresetName = '';
        local.formError = '';
        render();
        WB.toast(`已保存预设「${res.preset.name}」`);
      } catch (e) {
        local.formError = e.message;
        render();
      }
    });

    root.querySelector('#net-preview-btn')?.addEventListener('click', async () => {
      local.formError = '';
      try {
        await WB.rpc('net.preparePlan', {
          adapterId: selected?.id,
          mode: local.mode,
          address: local.address,
          mask: local.mask,
          gateway: local.gateway,
          savePresetName: local.savePresetName,
          routeDestination: local.routeDest,
          routeGateway: local.routeGw
        });
        local.screen = 'operation';
        render();
      } catch (e) {
        local.formError = e.message;
        render();
      }
    });

    root.querySelector('#net-adjust')?.addEventListener('click', async () => {
      await WB.rpc('net.cancelDraft');
      local.screen = 'editor';
      render();
    });
    root.querySelector('#net-cancel-draft')?.addEventListener('click', async () => {
      await WB.rpc('net.cancelDraft');
      local.screen = 'editor';
      render();
    });
    root.querySelector('#net-done-new')?.addEventListener('click', async () => {
      await WB.rpc('net.cancelDraft');
      local.screen = 'editor';
      syncFormFromAdapter(getSelected(WB.state.net), true);
      render();
    });

    root.querySelector('#net-commit')?.addEventListener('click', async () => {
      let confirmedWiFi = false;
      if (activeReport && !activeReport.isProbe && activeReport.service?.isWiFi &&
          formatCfg(activeReport.originalConfig) !== formatCfg(activeReport.targetConfig)) {
        confirmedWiFi = await WB.confirmModal({
          title: '确认修改无线 Wi-Fi 配置',
          message: `修改「${activeReport.service.customAlias || activeReport.service.name}」的 IPv4 配置可能导致当前网络连接中断。\n\n目标配置：${formatCfg(activeReport.targetConfig)}\n\n确认继续并触发系统 UAC 授权吗？`,
          confirmLabel: '继续并授权',
          cancelLabel: '取消',
          danger: true,
          defaultCancel: true
        });
        if (!confirmedWiFi) return;
      }
      try {
        await WB.rpc('net.submitPlan', { confirmedWiFi });
      } catch (e) {
        WB.toast(e.message);
      }
    });

    root.querySelector('#net-toggle-details')?.addEventListener('click', () => {
      local.detailsOpen = !local.detailsOpen;
      render();
    });

    root.querySelector('#net-auth-probe')?.addEventListener('click', async () => {
      try {
        await WB.rpc('net.prepareAuthProbe');
        local.screen = 'operation';
        render();
      } catch (e) { WB.toast(e.message); }
    });

    root.querySelector('#net-del-preset-btn')?.addEventListener('click', () => {
      WB.openModal({
        title: '管理当前网卡预设',
        narrow: true,
        bodyHtml: `<div class="col gap6">${presets.map(p => `
          <div class="space-between" style="padding:6px 8px;border:1px solid var(--line);border-radius:8px">
            <div><div class="strong small">${WB.esc(p.name)}</div><div class="mono tiny muted">${WB.esc(p.address)} / ${WB.esc(p.mask)}</div></div>
            <button class="btn tiny danger lined" data-del-pr="${WB.esc(p.id)}">删除</button>
          </div>`).join('')}</div>`,
        onMount: (m) => {
          m.querySelectorAll('[data-del-pr]').forEach(b => b.addEventListener('click', async () => {
            WB.state.net = await WB.rpc('net.deletePreset', { presetId: b.dataset.delPr });
            WB.closeModal();
            render();
            WB.toast('已删除预设');
          }));
        }
      });
    });

    root.querySelector('#net-clear-ledger')?.addEventListener('click', async () => {
      const ok = await WB.confirmModal({
        title: '清理路由账本记录',
        message: '仅清理本地账本记录（route-v1.json），不会自动删除 Windows 内核路由。请确认您已人工核对过 route print。',
        confirmLabel: '确认清理',
        danger: true,
        defaultCancel: true
      });
      if (ok) {
        WB.state.net = await WB.rpc('net.clearRouteLedgerManual');
        render();
      }
    });
  }

  document.addEventListener('click', () => {
    if (local.sendMenuOpen) { local.sendMenuOpen = false; if (WB.state.activeTab === 'network') render(); }
  });

  WB.registerTab('network', render);
})();
