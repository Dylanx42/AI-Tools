(() => {
  const ui = {
    sidebarOpen: true,
    scope: { kind: 'all', label: '全部目标', value: null, matchedIds: null },
    filter: 'all', // all | online | clean | review | abnormal
    search: '',
    sortCol: 'importOrder',
    sortAsc: true,
    chartVisible: false,
    chartModeOverride: null, // null | trend | distribution | comparison
    comparisonMetric: 'last', // last | avg | loss
    soloHostId: null,
    selectedId: null,
    openPopover: null, // add | discover | export | settings | criteria | baseline | rejected
    editorDraft: '',
    discoverCidr: '',
    scrollTop: 0
  };

  const ROW_HEIGHT = 38;
  const SERIES_COLORS = ['#9E4A33', '#207858', '#8394AB', '#2D2A24', '#B4590C', '#D0582C', '#325BCF', '#744CC0'];
  const SERIES_COLORS_DARK = ['#ECA48A', '#65D5AC', '#A1B2C8', '#F0EEE7', '#F6B35F', '#FF9161', '#7AA2F7', '#BB9AF7'];
  const STATE_LABELS = {
    pending: '未测', alive: '正常', degraded: '有丢包', unreachable: 'ICMP 无响应',
    resolveError: '解析失败', probeError: '本地失败', paused: '已暂停'
  };

  function isAbnormal(item) {
    return item.state === 'degraded' || item.state === 'unreachable' || item.state === 'resolveError' || item.state === 'probeError';
  }
  function isOnline(item) {
    return (item.state === 'alive' || item.state === 'degraded') && item.stats?.lastMs != null;
  }
  function isClean(item, hasBaseline) {
    if (!isOnline(item)) return false;
    if (hasBaseline) return item.intervalSent != null && item.intervalSent > 0 && item.intervalSent === item.intervalReceived;
    return item.stats.sent > 0 && item.stats.sent === item.stats.received;
  }
  function matchesFilter(item, filter, hasBaseline) {
    if (filter === 'online') return isOnline(item);
    if (filter === 'clean') return isClean(item, hasBaseline);
    if (filter === 'review') return !isClean(item, hasBaseline);
    if (filter === 'abnormal') return isAbnormal(item);
    return true;
  }

  function ipToNum(ip) {
    if (!ip) return -1;
    const m = /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/.exec(ip);
    if (!m) return -1;
    return (((+m[1] << 24) >>> 0) + (+m[2] << 16) + (+m[3] << 8) + +m[4]) >>> 0;
  }

  function computeScopedAndDisplayed(snap) {
    const all = snap.items || [];
    const hasBaseline = !!snap.baselineDate;
    let scoped = all;
    if (ui.scope.kind === 'checked') {
      scoped = all.filter(i => i.checked);
    } else if (ui.scope.kind === 'subnet') {
      scoped = all.filter(i => i.subnetCidr === ui.scope.value);
    } else if (ui.scope.kind === 'group') {
      const grp = (snap.groups || []).find(g => g.id === ui.scope.value);
      if (grp) {
        const set = new Set(grp.targets.map(t => t.toLowerCase()));
        scoped = all.filter(i => set.has(i.targetInput.toLowerCase()));
      } else {
        ui.scope = { kind: 'all', label: '全部目标', value: null, matchedIds: null };
      }
    } else if (ui.scope.kind === 'checklist' && ui.scope.matchedIds) {
      const set = new Set(ui.scope.matchedIds);
      scoped = all.filter(i => set.has(i.id));
    }

    const q = ui.search.trim().toLowerCase();
    if (q) {
      scoped = scoped.filter(i =>
        i.targetInput.toLowerCase().includes(q) ||
        (i.resolvedIP && i.resolvedIP.toLowerCase().includes(q)) ||
        (STATE_LABELS[i.state] || '').toLowerCase().includes(q)
      );
    }

    const counts = { all: scoped.length, online: 0, clean: 0, review: 0, abnormal: 0 };
    for (const it of scoped) {
      if (isOnline(it)) counts.online++;
      if (isClean(it, hasBaseline)) counts.clean++; else counts.review++;
      if (isAbnormal(it)) counts.abnormal++;
    }

    const filtered = scoped.filter(it => matchesFilter(it, ui.filter, hasBaseline));
    const displayed = filtered.slice();

    const dir = ui.sortAsc ? 1 : -1;
    const allIpv4 = displayed.length > 0 && displayed.every(i => ipToNum(i.targetInput) >= 0);
    displayed.sort((a, b) => {
      let cmp = 0;
      switch (ui.sortCol) {
        case 'target':
          cmp = allIpv4 ? (ipToNum(a.targetInput) - ipToNum(b.targetInput)) : a.targetInput.localeCompare(b.targetInput);
          break;
        case 'state': cmp = (STATE_LABELS[a.state] || '').localeCompare(STATE_LABELS[b.state] || ''); break;
        case 'last': cmp = (a.stats.lastMs ?? 1e9) - (b.stats.lastMs ?? 1e9); break;
        case 'avg': cmp = (a.stats.avgMs ?? 1e9) - (b.stats.avgMs ?? 1e9); break;
        case 'max': cmp = (a.stats.maxMs ?? 1e9) - (b.stats.maxMs ?? 1e9); break;
        case 'jitter': cmp = (a.stats.stdDevMs ?? 1e9) - (b.stats.stdDevMs ?? 1e9); break;
        case 'loss': cmp = lossPct(a) - lossPct(b); break;
        case 'intervalLoss': cmp = (a.intervalLossPercent ?? -1) - (b.intervalLossPercent ?? -1); break;
        default: cmp = a.importOrder - b.importOrder;
      }
      return cmp !== 0 ? cmp * dir : (a.importOrder - b.importOrder);
    });

    return { scoped, filteredInImportOrder: filtered, displayed, counts };
  }

  function lossPct(item) {
    return item.stats.sent > 0 ? ((item.stats.sent - item.stats.received) * 100) / item.stats.sent : 0;
  }

  function resolveChartMode(scoped) {
    const bulk = scoped.length > 12;
    const checkedCount = scoped.filter(i => i.checked).length;
    if (ui.chartModeOverride) {
      if (!bulk && ui.chartModeOverride === 'distribution') return 'trend';
      return ui.chartModeOverride;
    }
    if (!bulk) return 'trend';
    return (checkedCount >= 1 && checkedCount <= 8) ? 'trend' : 'distribution';
  }

  function computeSubnets(items) {
    const map = new Map();
    for (const it of items) {
      if (!it.subnetCidr) continue;
      let entry = map.get(it.subnetCidr);
      if (!entry) {
        entry = { cidr: it.subnetCidr, total: 0, alive: 0, abnormal: 0, rtts: [] };
        map.set(it.subnetCidr, entry);
      }
      entry.total++;
      if (it.state === 'alive') entry.alive++;
      else if (isAbnormal(it)) entry.abnormal++;
      if (it.stats.lastMs != null) entry.rtts.push(it.stats.lastMs);
    }
    return [...map.values()].sort((a, b) => ipToNum(a.cidr.split('/')[0]) - ipToNum(b.cidr.split('/')[0]));
  }

  function quantile(sorted, q) {
    if (!sorted.length) return null;
    const pos = (sorted.length - 1) * q;
    const lo = Math.floor(pos), hi = Math.ceil(pos);
    if (lo === hi) return sorted[lo];
    return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo);
  }

  function render() {
    const root = document.getElementById('pane-pingTop');
    const snap = WB.state.ping;
    if (!snap) return;

    const all = snap.items || [];
    if (all.length === 0) ui.chartVisible = false;
    const hasBaseline = !!snap.baselineDate;
    const { scoped, filteredInImportOrder, displayed, counts } = computeScopedAndDisplayed(snap);
    const allSubnets = computeSubnets(all);
    const wide = window.innerWidth >= 1040;
    const showSidebar = wide ? ui.sidebarOpen : ui.sidebarOpen && window.innerWidth >= 1040 ? true : ui.drawerOpen;
    const chartMode = resolveChartMode(scoped);

    // Health stats across scoped items
    let totalSent = 0, totalRecv = 0, weightedSum = 0, aliveCount = 0;
    for (const it of scoped) {
      totalSent += it.stats.sent;
      totalRecv += it.stats.received;
      if (it.stats.received > 0 && it.stats.avgMs != null) weightedSum += it.stats.avgMs * it.stats.received;
      if (it.state === 'alive') aliveCount++;
    }
    const overallLoss = totalSent > 0 ? ((totalSent - totalRecv) * 100) / totalSent : 0;
    const weightedAvg = totalRecv > 0 ? weightedSum / totalRecv : null;
    const checkedTotal = all.filter(i => i.checked).length;

    const diagIfaces = WB.state.net?.diagnosticInterfaces || [];
    const activeTargetCount = all.filter(i => !i.isPaused).length;
    const ppsWarning = activeTargetCount / 100 > snap.probeIntervalSeconds;

    root.innerHTML = `
      <div class="ping-layout">
        ${(!wide && ui.drawerOpen) ? '<div class="ping-scrim" id="pt-scrim"></div>' : ''}
        ${showSidebar ? `
          <aside class="ping-sidebar ${!wide ? 'drawer' : ''}">
            <div class="col gap4">
              <button class="sidebar-btn ${ui.scope.kind === 'all' ? 'active' : ''}" data-pt-scope="all">
                <span>全部目标</span><span class="mono tiny muted">${all.length}</span>
              </button>
              <button class="sidebar-btn ${ui.scope.kind === 'checked' ? 'active' : ''}" data-pt-scope="checked">
                <span>已勾选对比</span><span class="mono tiny muted">${checkedTotal}</span>
              </button>
            </div>

            <div>
              <div class="sidebar-section-title">
                <span>常用目标组</span>
                <button class="btn icon-only tiny" id="pt-add-group" title="将当前列表存为组">${window.WB_ICONS.svg('plus', 13)}</button>
              </div>
              <div class="col gap4">
                ${(snap.groups || []).length === 0
                  ? '<div class="muted tiny" style="padding:4px 8px">暂无常用目标组</div>'
                  : snap.groups.map(g => `
                    <div class="sidebar-btn ${ui.scope.kind === 'group' && ui.scope.value === g.id ? 'active' : ''}" data-pt-group="${WB.esc(g.id)}">
                      <span class="truncate">${WB.esc(g.name)}</span>
                      <div class="row gap4">
                        <span class="mono tiny muted">${g.targets.length}</span>
                        <button class="btn icon-only tiny" data-grp-menu="${WB.esc(g.id)}" title="重命名/删除">…</button>
                      </div>
                    </div>`).join('')}
              </div>
            </div>

            <div>
              <div class="sidebar-section-title"><span>网段分布 (/24)</span><span class="tiny">${allSubnets.length}</span></div>
              <div class="col gap4">
                ${allSubnets.length === 0
                  ? '<div class="muted tiny" style="padding:4px 8px">导入 IPv4 后自动聚合</div>'
                  : allSubnets.map(sn => `
                    <button class="sidebar-btn ${ui.scope.kind === 'subnet' && ui.scope.value === sn.cidr ? 'active' : ''}" data-pt-subnet="${WB.esc(sn.cidr)}">
                      <span class="mono small">${WB.esc(sn.cidr)}</span>
                      <span class="mono tiny ${sn.abnormal > 0 ? 'failure' : 'muted'}">${sn.total}</span>
                    </button>`).join('')}
              </div>
            </div>
          </aside>` : ''}

        <div class="ping-main">
          <div class="ping-header">
            <div class="row gap8">
              <button class="btn icon-only small lined" id="pt-toggle-side" title="展开/收起侧栏">${window.WB_ICONS.svg('sidebar', 15)}</button>
              <h1 class="page-title">批量 Ping</h1>
              <span class="pill ${snap.monitoring && !snap.globallyPaused ? 'healthy-soft' : ''}">
                ${snap.monitoring ? (snap.globallyPaused ? '已暂停' : '监控中') : '未开始'}${hasBaseline ? ` · 起点 ${WB.formatTime(snap.baselineDate)}` : ''}
              </span>
            </div>

            <div class="row gap6 wrap">
              <button class="btn primary" id="pt-start-pause">
                ${snap.monitoring && !snap.globallyPaused
                  ? `${window.WB_ICONS.svg('pause', 13)} 暂停监控`
                  : snap.monitoring && snap.globallyPaused
                    ? `${window.WB_ICONS.svg('play', 13)} 恢复监控`
                    : `${window.WB_ICONS.svg('play', 13)} 开始监控`}
              </button>
              ${snap.monitoring ? `<button class="btn lined small" id="pt-stop">${window.WB_ICONS.svg('stop', 13)} 停止</button>` : ''}
              <button class="btn lined small" id="pt-paste" title="从剪贴板导入 (Ctrl+V)">${window.WB_ICONS.svg('clipboard', 13)} 粘贴目标</button>

              <div class="popover-anchor">
                <button class="btn lined small" id="pt-open-add">${window.WB_ICONS.svg('plus', 13)} 添加 / 导入</button>
                ${ui.openPopover === 'add' ? renderAddPopover() : ''}
              </div>

              <div class="popover-anchor">
                <button class="btn lined small" id="pt-open-export" ${all.length === 0 ? 'disabled' : ''}>${window.WB_ICONS.svg('download', 13)} 导出</button>
                ${ui.openPopover === 'export' ? `
                  <div class="popover-menu right">
                    <div class="menu-section">导出当前筛选与排序（${displayed.length} 台）</div>
                    <button class="menu-item" data-pt-export="md">Markdown 报告 (.md)</button>
                    <button class="menu-item" data-pt-export="json">JSON 报告 (.json)</button>
                    <button class="menu-item" data-pt-export="csv">CSV 表格 (.csv)</button>
                  </div>` : ''}
              </div>

              <button class="btn lined small" id="pt-clear-stats" ${all.length === 0 ? 'disabled' : ''} title="清零统计">${window.WB_ICONS.svg('refresh', 13)} 清零</button>
              <button class="btn lined small danger" id="pt-clear-all" ${all.length === 0 ? 'disabled' : ''} title="清空列表">${window.WB_ICONS.svg('trash', 13)} 清空</button>

              <div class="popover-anchor">
                <button class="btn lined icon-only small" id="pt-open-settings" title="探测设置">${window.WB_ICONS.svg('settings', 14)}</button>
                ${ui.openPopover === 'settings' ? renderSettingsPopover(snap, diagIfaces, ppsWarning) : ''}
              </div>
            </div>
          </div>

          ${(snap.statusMessage || snap.discovering || (snap.lastRejectedInputs && snap.lastRejectedInputs.length > 0)) ? `
            <div class="ping-notice">
              <span class="truncate">${WB.esc(snap.statusMessage || '')}</span>
              <div class="row gap6">
                ${snap.discovering ? '<button class="btn tiny danger lined" id="pt-stop-disc">停止发现</button>' : ''}
                ${snap.lastRejectedInputs?.length ? `
                  <div class="popover-anchor">
                    <button class="btn tiny warning lined" id="pt-open-rej">未导入 ${snap.lastRejectedInputs.length} 项</button>
                    ${ui.openPopover === 'rejected' ? `
                      <div class="popover-menu right wide" style="max-height:240px;overflow:auto">
                        <div class="menu-section">未导入原因</div>
                        ${snap.lastRejectedInputs.slice(0, 30).map(r => `<div class="tiny" style="padding:3px 6px"><b class="mono">${WB.esc(r.input)}</b>：${WB.esc(r.reason)}</div>`).join('')}
                      </div>` : ''}
                  </div>` : ''}
              </div>
            </div>` : ''}

          ${all.length === 0 ? renderEmptyState() : `
            <div class="ping-accept-bar">
              <div class="filter-pills">
                ${[
                  ['all', '全部', counts.all],
                  ['online', '只看连通', counts.online],
                  ['clean', hasBaseline ? '区间零丢包' : '零丢包', counts.clean],
                  ['review', '待复核', counts.review],
                  ['abnormal', '只看异常', counts.abnormal]
                ].map(([k, lbl, c]) => `
                  <button class="filter-pill ${ui.filter === k ? 'active' : ''}" data-pt-filter="${k}">
                    <span>${lbl}</span><span class="cnt mono">${c}</span>
                  </button>`).join('')}
                <div class="popover-anchor">
                  <button class="btn icon-only tiny" id="pt-open-criteria" title="判定标准说明">?</button>
                  ${ui.openPopover === 'criteria' ? `
                    <div class="popover-menu wide">
                      <div class="menu-section">上线核对与异常判定标准</div>
                      <div class="tiny" style="padding:4px 8px;line-height:1.65">
                        <b>只看连通</b>：最近一次有应答且未暂停（曾丢包刚恢复的目标会同时出现在连通与异常）。<br>
                        <b>零丢包 / 区间零丢包</b>：当前连通且全部样本（或起点后样本）无丢包。<br>
                        <b>待复核</b>：除零丢包外的全部目标（未测、暂停、有丢包、起点后加入或已清零）。<br>
                        <b>只看异常</b>：累计丢包 ≥ 10%、最近 10 次丢包 ≥ 20%、最近超时、连续 3 次超时无响应或解析失败。
                      </div>
                    </div>` : ''}
                </div>
              </div>

              <div class="row gap6 wrap">
                <div class="popover-anchor">
                  <button class="btn lined small ${hasBaseline ? 'accent' : ''}" id="pt-baseline-btn">
                    ${window.WB_ICONS.svg('flag', 13)} ${hasBaseline ? '已标记 ▾' : '标记起点'}
                  </button>
                  ${ui.openPopover === 'baseline' ? `
                    <div class="popover-menu right">
                      <button class="menu-item" id="pt-mark-baseline">重新标记起点</button>
                      <button class="menu-item danger" id="pt-clear-baseline">取消起点，按累计统计</button>
                    </div>` : ''}
                </div>
                <button class="btn lined small" id="pt-checklist-btn">核对清单</button>
                <button class="btn lined small" id="pt-handover-btn">交接单</button>
                <button class="btn lined small" id="pt-copy-online">复制连通 IP</button>
              </div>
            </div>

            ${ui.chartVisible ? `
              <div class="ping-health-kpis">
                <div class="kpi-cell"><div class="tiny muted">正常目标</div><div class="kpi-val mono healthy">${aliveCount}<span class="kpi-unit">/ ${scoped.length}</span></div></div>
                <div class="kpi-cell"><div class="tiny muted">累计发送</div><div class="kpi-val mono">${totalSent.toLocaleString()}<span class="kpi-unit">包</span></div></div>
                <div class="kpi-cell"><div class="tiny muted">综合丢包率</div><div class="kpi-val mono ${overallLoss >= 10 ? 'failure' : overallLoss > 0 ? 'warning' : ''}">${overallLoss.toFixed(1)}<span class="kpi-unit">%</span></div></div>
                <div class="kpi-cell"><div class="tiny muted">加权平均延迟</div><div class="kpi-val mono">${weightedAvg != null ? weightedAvg.toFixed(1) : '—'}<span class="kpi-unit">ms</span></div></div>
              </div>
              ${renderChartPanel(scoped, filteredInImportOrder, chartMode, hasBaseline)}
            ` : `
              <div class="ping-health-compact">
                <span>正常 <b class="mono healthy">${aliveCount}/${scoped.length}</b></span>
                <span>累计发送 <b class="mono">${totalSent.toLocaleString()}</b></span>
                <span>综合丢包 <b class="mono ${overallLoss >= 10 ? 'failure' : overallLoss > 0 ? 'warning' : ''}">${overallLoss.toFixed(1)}%</b></span>
                <span>平均延迟 <b class="mono">${weightedAvg != null ? weightedAvg.toFixed(1) + ' ms' : '—'}</b></span>
              </div>
            `}

            <div class="ping-tools-bar">
              <div class="row gap8">
                <span class="strong">目标列表</span>
                <span class="mono tiny muted">${displayed.length} 项</span>
                ${ui.scope.kind !== 'all' ? `<button class="scope-chip" id="pt-clear-scope" title="取消圈选">${WB.esc(ui.scope.label)} ✕</button>` : ''}
                <button class="btn lined small" id="pt-toggle-chart">${window.WB_ICONS.svg('chart', 13)} ${ui.chartVisible ? '收起图表' : '显示图表'}</button>
              </div>
              <div class="row gap6">
                <input class="input small" id="pt-search" style="width:185px" value="${WB.esc(ui.search)}" placeholder="搜索目标 / IP / 状态">
                <select class="select small" id="pt-sort">
                  <option value="importOrder" ${ui.sortCol === 'importOrder' ? 'selected' : ''}>按导入顺序</option>
                  <option value="target" ${ui.sortCol === 'target' ? 'selected' : ''}>按目标地址</option>
                  <option value="state" ${ui.sortCol === 'state' ? 'selected' : ''}>按状态</option>
                  <option value="last" ${ui.sortCol === 'last' ? 'selected' : ''}>按最近延迟</option>
                  <option value="avg" ${ui.sortCol === 'avg' ? 'selected' : ''}>按平均延迟</option>
                  <option value="max" ${ui.sortCol === 'max' ? 'selected' : ''}>按峰值延迟</option>
                  <option value="loss" ${ui.sortCol === 'loss' ? 'selected' : ''}>按丢包率</option>
                  ${hasBaseline ? `<option value="intervalLoss" ${ui.sortCol === 'intervalLoss' ? 'selected' : ''}>按区间丢包</option>` : ''}
                </select>
                <button class="btn lined small" id="pt-save-group-btn">存为组</button>
              </div>
            </div>

            <div class="ping-table-wrap">
              <div class="ping-thead ping-cols ${hasBaseline ? 'with-interval' : ''}">
                <div><button class="wb-chk ${displayed.length > 0 && displayed.every(i => i.checked) ? 'on' : ''}" id="pt-chk-all" title="全选当前筛选">${displayed.length > 0 && displayed.every(i => i.checked) ? '✓' : ''}</button></div>
                <div><button class="${ui.sortCol === 'target' ? 'sorted' : ''}" data-sort="target">目标 IP</button></div>
                <div><button class="${ui.sortCol === 'state' ? 'sorted' : ''}" data-sort="state">状态</button></div>
                <div class="num-col"><button class="${ui.sortCol === 'last' ? 'sorted' : ''}" data-sort="last">最近</button></div>
                <div class="num-col"><button class="${ui.sortCol === 'avg' ? 'sorted' : ''}" data-sort="avg">平均</button></div>
                <div class="num-col"><button class="${ui.sortCol === 'max' ? 'sorted' : ''}" data-sort="max">峰值</button></div>
                ${hasBaseline ? `
                  <div class="num-col"><button class="${ui.sortCol === 'loss' ? 'sorted' : ''}" data-sort="loss">丢包率</button></div>
                  <div class="num-col"><button class="${ui.sortCol === 'intervalLoss' ? 'sorted' : ''}" data-sort="intervalLoss">区间丢包</button></div>
                ` : `
                  <div class="num-col"><button class="${ui.sortCol === 'jitter' ? 'sorted' : ''}" data-sort="jitter">抖动</button></div>
                  <div class="num-col"><button class="${ui.sortCol === 'loss' ? 'sorted' : ''}" data-sort="loss">丢包率</button></div>
                `}
                <div></div>
              </div>
              <div class="ping-tbody-viewport" id="pt-viewport">
                <div id="pt-spacer" style="position:relative;height:${displayed.length * ROW_HEIGHT}px"></div>
              </div>
            </div>
          `}
        </div>
      </div>
    `;

    bindEvents(snap, scoped, filteredInImportOrder, displayed, hasBaseline, chartMode);
    if (all.length > 0) {
      renderVirtualRows(displayed, hasBaseline);
      if (ui.chartVisible) drawActiveChart(scoped, filteredInImportOrder, chartMode, hasBaseline);
    }
  }

  function renderEmptyState() {
    return `
      <div class="ping-empty-wrap">
        <div class="ping-empty-card">
          <div class="space-between">
            <div>
              <h2 style="margin:0;font-size:17px">添加探测目标</h2>
              <div class="muted small">支持粘贴 Excel 多行多列、IPv4、域名或 CIDR（最大 /22），上限 16,384 台；也可直接按 Ctrl+V 粘贴。</div>
            </div>
          </div>
          <textarea class="textarea mono" id="pt-empty-editor" rows="7" placeholder="每行或用空格、逗号、制表符分隔，例如：&#10;192.168.1.1&#10;10.0.0.0/24&#10;www.baidu.com">${WB.esc(ui.editorDraft)}</textarea>
          <div class="space-between wrap">
            <div class="row gap6">
              <button class="btn lined small" id="pt-empty-file">导入文件…</button>
              <button class="btn lined small" id="pt-empty-disc">发现在线主机…</button>
              <button class="btn lined small" id="pt-empty-paste">粘贴并加入</button>
            </div>
            <button class="btn primary" id="pt-empty-add">添加到列表</button>
          </div>
        </div>
      </div>
    `;
  }

  function renderAddPopover() {
    return `
      <div class="popover-menu right xl" id="pt-add-pop">
        <div class="menu-section">追加探测目标（自动去重）</div>
        <textarea class="textarea mono full-width" id="pt-pop-editor" rows="5" placeholder="输入 IP、主机名或 CIDR（最大 /22）">${WB.esc(ui.editorDraft)}</textarea>
        <div class="space-between" style="margin-top:8px">
          <div class="row gap6">
            <button class="btn lined small" id="pt-pop-file">导入文件…</button>
            <button class="btn lined small" id="pt-pop-disc">发现主机…</button>
          </div>
          <button class="btn primary small" id="pt-pop-submit">添加到列表</button>
        </div>
      </div>
    `;
  }

  function renderSettingsPopover(snap, diagIfaces, ppsWarning) {
    return `
      <div class="popover-menu right wide" id="pt-settings-pop">
        <div class="menu-section">探测设置</div>
        <div class="col gap10" style="padding:4px 6px">
          <div class="field-group">
            <label>探测间隔</label>
            <select class="select small" id="pt-opt-interval">
              ${[0.5, 1, 2, 5].map(v => `<option value="${v}" ${snap.probeIntervalSeconds === v ? 'selected' : ''}>${v} 秒</option>`).join('')}
            </select>
          </div>
          <div class="field-group">
            <label>单目标历史采样点数</label>
            <select class="select small" id="pt-opt-cap">
              ${[60, 120, 300].map(v => `<option value="${v}" ${snap.bufferCapacity === v ? 'selected' : ''}>${v} 点</option>`).join('')}
            </select>
          </div>
          <div class="field-group">
            <label>出接口（Windows IcmpSendEcho2Ex 绑定源 IP）</label>
            <select class="select small" id="pt-opt-iface">
              <option value="" ${!snap.selectedInterface ? 'selected' : ''}>系统自动选路</option>
              ${diagIfaces.map(i => `<option value="${WB.esc(i.name)}" ${snap.selectedInterface === i.name ? 'selected' : ''}>${WB.esc(i.displayName)} (${WB.esc(i.iPv4Address || i.ipv4Address)})</option>`).join('')}
            </select>
          </div>
          ${ppsWarning ? '<div class="tiny warning">当前活跃目标较多，受 100 pps 安全发包速率限制，单轮实际间隔将自动拉长。</div>' : ''}
        </div>
      </div>
    `;
  }

  function renderChartPanel(scoped, filteredInImportOrder, chartMode, hasBaseline) {
    const bulk = scoped.length > 12;
    const trendLabel = bulk && scoped.filter(i => i.checked).length === 0 ? '异常走势' : '实时趋势';
    const compLabel = bulk ? '逐台基线' : '逐台对比';
    const rtts = scoped.map(i => i.stats.lastMs).filter(v => v != null).sort((a, b) => a - b);
    const p50 = quantile(rtts, 0.5), p95 = quantile(rtts, 0.95), p99 = quantile(rtts, 0.99);
    const subnets = computeSubnets(scoped);

    return `
      <div class="ping-chart-panel">
        <div class="space-between wrap">
          <div class="row gap8">
            <div class="mode-capsule">
              ${bulk ? `<button class="${chartMode === 'distribution' ? 'active' : ''}" data-chart-mode="distribution">网段与分布</button>` : ''}
              <button class="${chartMode === 'trend' ? 'active' : ''}" data-chart-mode="trend">${trendLabel}</button>
              <button class="${chartMode === 'comparison' ? 'active' : ''}" data-chart-mode="comparison">${compLabel}</button>
            </div>
            ${chartMode === 'comparison' ? `
              <div class="mode-capsule">
                <button class="${ui.comparisonMetric === 'last' ? 'active' : ''}" data-comp-metric="last">最近</button>
                <button class="${ui.comparisonMetric === 'avg' ? 'active' : ''}" data-comp-metric="avg">平均</button>
                <button class="${ui.comparisonMetric === 'loss' ? 'active' : ''}" data-comp-metric="loss">丢包率</button>
              </div>` : ''}
          </div>
          <div id="pt-chart-legend" class="row gap8 wrap tiny"></div>
        </div>

        ${chartMode === 'distribution' ? `
          <div class="dist-split">
            <div class="col gap6">
              <div class="row gap12 tiny muted mono">
                <span>P50 <b>${p50 != null ? p50.toFixed(1) + 'ms' : '—'}</b></span>
                <span>P95 <b>${p95 != null ? p95.toFixed(1) + 'ms' : '—'}</b></span>
                <span>P99 <b>${p99 != null ? p99.toFixed(1) + 'ms' : '—'}</b></span>
              </div>
              <div class="grow" style="position:relative;min-height:150px">
                <canvas id="pt-chart-canvas" style="width:100%;height:100%;display:block"></canvas>
              </div>
            </div>
            <div class="subnet-scroll">
              ${subnets.length === 0 ? '<div class="muted small">暂无 IPv4 网段数据</div>' : subnets.map(sn => {
                const okPct = sn.total ? (sn.alive * 100 / sn.total) : 0;
                const badPct = sn.total ? (sn.abnormal * 100 / sn.total) : 0;
                const sRtts = sn.rtts.slice().sort((a, b) => a - b);
                const mean = sRtts.length ? sRtts.reduce((a, b) => a + b, 0) / sRtts.length : null;
                const snP95 = quantile(sRtts, 0.95);
                return `
                  <button class="subnet-row" data-pt-subnet="${WB.esc(sn.cidr)}" title="点击圈选此网段">
                    <span class="mono strong">${WB.esc(sn.cidr)}</span>
                    <div class="col gap4">
                      <div class="subnet-bar"><span class="ok" style="width:${okPct}%"></span><span class="bad" style="width:${badPct}%"></span></div>
                      <span class="tiny muted">正常 ${sn.alive} / 异常 ${sn.abnormal}</span>
                    </div>
                    <span class="mono tiny num-col">${mean != null ? mean.toFixed(1) + 'ms' : '—'}</span>
                    <span class="mono tiny muted num-col">P95 ${snP95 != null ? snP95.toFixed(0) : '—'}</span>
                  </button>`;
              }).join('')}
            </div>
          </div>
        ` : `
          <div class="ping-chart-canvas-wrap">
            <canvas id="pt-chart-canvas"></canvas>
          </div>
        `}
      </div>
    `;
  }

  function renderVirtualRows(displayed, hasBaseline) {
    const vp = document.getElementById('pt-viewport');
    const spacer = document.getElementById('pt-spacer');
    if (!vp || !spacer) return;

    vp.scrollTop = ui.scrollTop;
    const vpHeight = vp.clientHeight || 360;
    const startIdx = Math.max(0, Math.floor(vp.scrollTop / ROW_HEIGHT) - 6);
    const endIdx = Math.min(displayed.length, Math.ceil((vp.scrollTop + vpHeight) / ROW_HEIGHT) + 8);

    const frag = [];
    for (let i = startIdx; i < endIdx; i++) {
      const it = displayed[i];
      const lp = lossPct(it);
      const lossText = it.stats.sent === 0 ? '—' : (lp > 0 && lp < 0.1 ? '<0.1%' : lp.toFixed(1) + '%');
      const lossColor = lp >= 10 ? 'var(--failure)' : lp > 0 ? 'var(--warning)' : 'var(--ink)';
      const stDot = it.state === 'alive' ? 'var(--healthy)'
        : it.state === 'degraded' ? 'var(--warning)'
        : (it.state === 'unreachable' || it.state === 'resolveError' || it.state === 'probeError') ? 'var(--failure)'
        : 'var(--muted)';

      const iLoss = it.intervalLossPercent;
      const iLossText = it.intervalSent == null ? '待测' : it.intervalSent === 0 ? '—' : (iLoss > 0 && iLoss < 0.1 ? '<0.1%' : iLoss.toFixed(1) + '%');
      const iLossColor = it.intervalSent == null ? 'var(--muted)' : iLoss >= 10 ? 'var(--failure)' : iLoss > 0 ? 'var(--warning)' : 'var(--healthy)';

      frag.push(`
        <div class="ping-row ping-cols ${hasBaseline ? 'with-interval' : ''} ${ui.selectedId === it.id ? 'selected' : ''}"
             style="top:${i * ROW_HEIGHT}px" data-row-id="${WB.esc(it.id)}">
          <div><button class="wb-chk ${it.checked ? 'on' : ''}" data-chk-id="${WB.esc(it.id)}">${it.checked ? '✓' : ''}</button></div>
          <div class="row gap6 truncate">
            <span class="mono strong truncate">${WB.esc(it.targetInput)}</span>
            ${it.resolvedIP && it.resolvedIP !== it.targetInput ? `<span class="mono tiny muted truncate">${WB.esc(it.resolvedIP)}</span>` : ''}
          </div>
          <div class="row gap6 truncate"><span class="dot" style="color:${stDot}"></span><span class="small truncate">${STATE_LABELS[it.state] || it.state}</span></div>
          <div class="mono num-col">${it.stats.lastMs != null ? it.stats.lastMs.toFixed(1) : '—'}</div>
          <div class="mono num-col muted">${it.stats.avgMs != null ? it.stats.avgMs.toFixed(1) : '—'}</div>
          <div class="mono num-col muted">${it.stats.maxMs != null ? it.stats.maxMs.toFixed(1) : '—'}</div>
          ${hasBaseline ? `
            <div class="loss-bar-wrap mono" style="color:${lossColor}">
              <span>${lossText}</span>
              <span class="loss-bar"><i style="width:${Math.min(100, lp)}%;background:${lp >= 10 ? 'var(--failure)' : 'var(--warning)'}"></i></span>
            </div>
            <div class="mono num-col" style="color:${iLossColor}">${iLossText}</div>
          ` : `
            <div class="mono num-col muted">${it.stats.stdDevMs != null ? it.stats.stdDevMs.toFixed(1) : '—'}</div>
            <div class="loss-bar-wrap mono" style="color:${lossColor}">
              <span>${lossText}</span>
              <span class="loss-bar"><i style="width:${Math.min(100, lp)}%;background:${lp >= 10 ? 'var(--failure)' : 'var(--warning)'}"></i></span>
            </div>
          `}
          <div class="num-col"><button class="btn icon-only tiny" data-detail-id="${WB.esc(it.id)}" title="采样详情">›</button></div>
        </div>
      `);
    }

    spacer.innerHTML = frag.join('');
    spacer.querySelectorAll('[data-chk-id]').forEach(b => b.addEventListener('click', (e) => {
      e.stopPropagation();
      const it = displayed.find(x => x.id === b.dataset.chkId);
      if (it) WB.rpc('ping.setHostChecked', { id: it.id, checked: !it.checked });
    }));
    spacer.querySelectorAll('[data-detail-id]').forEach(b => b.addEventListener('click', (e) => {
      e.stopPropagation();
      const it = displayed.find(x => x.id === b.dataset.detailId);
      if (it) openSampleDetails(it);
    }));
    spacer.querySelectorAll('[data-row-id]').forEach(row => {
      row.addEventListener('click', () => {
        ui.selectedId = row.dataset.rowId;
        spacer.querySelectorAll('.ping-row.selected').forEach(x => x.classList.remove('selected'));
        row.classList.add('selected');
      });
      row.addEventListener('contextmenu', (e) => {
        e.preventDefault();
        const it = displayed.find(x => x.id === row.dataset.rowId);
        if (!it) return;
        const snap = WB.state.ping;
        WB.showContextMenu(e.clientX, e.clientY, [
          { label: '采样详情…', onClick: () => openSampleDetails(it) },
          { label: it.isPaused ? '恢复此目标' : '暂停此目标', disabled: snap.globallyPaused, onClick: () => WB.rpc('ping.toggleHostPaused', { id: it.id }) },
          { label: '复制目标地址', onClick: () => WB.copyText(it.resolvedIP || it.targetInput, '目标地址') },
          { sep: true },
          { label: '发送到：路径追踪', onClick: () => WB.sendToTab('pingTop', 'mtr', it.targetInput, snap.selectedInterface) },
          { label: '发送到：端口检测', onClick: () => WB.sendToTab('pingTop', 'nmap', it.targetInput, snap.selectedInterface) },
          { label: '发送到：综合诊断', onClick: () => WB.sendToTab('pingTop', 'joint', it.targetInput, snap.selectedInterface) },
          { sep: true },
          { label: '移除目标', danger: true, onClick: () => WB.rpc('ping.removeHost', { id: it.id }) }
        ]);
      });
    });
  }

  function drawActiveChart(scoped, filteredInImportOrder, mode, hasBaseline) {
    const canvas = document.getElementById('pt-chart-canvas');
    if (!canvas) return;
    const dpr = window.devicePixelRatio || 1;
    const rect = canvas.getBoundingClientRect();
    if (rect.width < 20 || rect.height < 20) return;
    canvas.width = Math.round(rect.width * dpr);
    canvas.height = Math.round(rect.height * dpr);
    const ctx = canvas.getContext('2d');
    ctx.scale(dpr, dpr);
    const W = rect.width, H = rect.height;
    const cs = getComputedStyle(document.body);
    const ink = cs.getPropertyValue('--ink').trim();
    const muted = cs.getPropertyValue('--muted').trim();
    const line = cs.getPropertyValue('--line').trim();
    const healthy = cs.getPropertyValue('--healthy').trim();
    const warning = cs.getPropertyValue('--warning').trim();
    const failure = cs.getPropertyValue('--failure').trim();
    const signal = cs.getPropertyValue('--signal').trim();
    const refColor = cs.getPropertyValue('--reference').trim();
    const palette = document.body.dataset.theme === 'dark' ? SERIES_COLORS_DARK : SERIES_COLORS;
    const legendEl = document.getElementById('pt-chart-legend');

    if (mode === 'distribution') {
      const buckets = [
        { label: '<10ms', count: 0, color: healthy },
        { label: '10-30', count: 0, color: healthy },
        { label: '30-80', count: 0, color: warning },
        { label: '>80ms', count: 0, color: failure },
        { label: '无响应', count: 0, color: failure },
        { label: '无采样', count: 0, color: muted }
      ];
      for (const it of scoped) {
        if (it.stats.sent === 0) buckets[5].count++;
        else if (it.stats.lastMs == null) buckets[4].count++;
        else if (it.stats.lastMs < 10) buckets[0].count++;
        else if (it.stats.lastMs < 30) buckets[1].count++;
        else if (it.stats.lastMs < 80) buckets[2].count++;
        else buckets[3].count++;
      }
      const vis = buckets[5].count > 0 ? buckets : buckets.slice(0, 5);
      const maxC = Math.max(1, ...vis.map(b => b.count));
      const padB = 22, padT = 18;
      const colW = W / vis.length;
      ctx.font = '11px "Segoe UI", sans-serif';
      ctx.textAlign = 'center';
      vis.forEach((b, i) => {
        const barH = Math.max(2, (b.count / maxC) * (H - padB - padT));
        const bw = Math.min(34, colW * 0.56);
        const x = i * colW + (colW - bw) / 2;
        const y = H - padB - barH;
        ctx.fillStyle = b.color;
        ctx.beginPath();
        ctx.roundRect(x, y, bw, barH, [4, 4, 0, 0]);
        ctx.fill();
        ctx.fillStyle = ink;
        ctx.fillText(String(b.count), i * colW + colW / 2, y - 4);
        ctx.fillStyle = muted;
        ctx.fillText(b.label, i * colW + colW / 2, H - 6);
      });
      if (legendEl) legendEl.innerHTML = '<span class="muted">点击右侧 /24 网段条可圈选对应子网</span>';
      return;
    }

    if (mode === 'trend') {
      const checked = scoped.filter(i => i.checked).slice(0, 8);
      let series = checked;
      if (series.length === 0) {
        if (scoped.length <= 12) series = scoped.filter(i => i.stats.samples.length > 0).slice(0, 8);
        else {
          series = scoped.slice().sort((a, b) => {
            const ab = (isAbnormal(b) ? 1 : 0) - (isAbnormal(a) ? 1 : 0);
            if (ab !== 0) return ab;
            const lp = lossPct(b) - lossPct(a);
            if (Math.abs(lp) > 0.01) return lp;
            return (b.stats.lastMs ?? b.stats.avgMs ?? 0) - (a.stats.lastMs ?? a.stats.avgMs ?? 0);
          }).slice(0, 5);
        }
      }

      if (legendEl) {
        legendEl.innerHTML = series.map((s, idx) => `
          <button class="btn ghost tiny" data-solo="${WB.esc(s.id)}" style="opacity:${ui.soloHostId && ui.soloHostId !== s.id ? 0.35 : 1};padding:0 5px">
            <span style="width:10px;height:2.5px;background:${palette[idx % palette.length]};display:inline-block"></span>
            <span class="mono">${WB.esc(s.targetInput)}</span>
          </button>`).join('');
        legendEl.querySelectorAll('[data-solo]').forEach(b => b.addEventListener('click', () => {
          ui.soloHostId = ui.soloHostId === b.dataset.solo ? null : b.dataset.solo;
          drawActiveChart(scoped, filteredInImportOrder, mode, hasBaseline);
        }));
      }

      const padL = 42, padR = 12, padT = 12, padB = 22;
      const plotW = W - padL - padR, plotH = H - padT - padB;
      let maxRtt = 10, maxLen = 1;
      const activeSeries = ui.soloHostId ? series.filter(s => s.id === ui.soloHostId) : series;
      for (const s of activeSeries) {
        const pts = s.stats.samples.slice(-60);
        maxLen = Math.max(maxLen, pts.length);
        for (const p of pts) if (p.rttMs != null && p.rttMs > maxRtt) maxRtt = p.rttMs;
      }
      maxRtt = Math.ceil(maxRtt * 1.15);

      // Grid
      ctx.strokeStyle = line;
      ctx.lineWidth = 1;
      ctx.font = '11px Consolas, monospace';
      ctx.fillStyle = muted;
      ctx.textAlign = 'right';
      for (let g = 0; g <= 3; g++) {
        const y = padT + (plotH * g) / 3;
        ctx.beginPath(); ctx.moveTo(padL, y); ctx.lineTo(W - padR, y); ctx.stroke();
        const val = maxRtt * (1 - g / 3);
        ctx.fillText(val.toFixed(val < 10 ? 1 : 0), padL - 6, y + 4);
      }

      // Series lines + timeout ×
      series.forEach((s, idx) => {
        if (ui.soloHostId && ui.soloHostId !== s.id) return;
        const pts = s.stats.samples.slice(-60);
        if (!pts.length) return;
        ctx.strokeStyle = palette[idx % palette.length];
        ctx.lineWidth = 1.8;
        ctx.setLineDash(idx >= 4 ? [5, 3] : []);
        ctx.beginPath();
        let penDown = false;
        pts.forEach((p, pi) => {
          const x = padL + (pts.length === 1 ? plotW : (pi / Math.max(1, maxLen - 1)) * plotW);
          if (p.rttMs == null) {
            penDown = false;
            const ty = H - padB - 4 - (idx % 4) * 3;
            ctx.save();
            ctx.setLineDash([]);
            ctx.strokeStyle = failure;
            ctx.lineWidth = 1.5;
            ctx.beginPath();
            ctx.moveTo(x - 3, ty - 3); ctx.lineTo(x + 3, ty + 3);
            ctx.moveTo(x + 3, ty - 3); ctx.lineTo(x - 3, ty + 3);
            ctx.stroke();
            ctx.restore();
          } else {
            const y = padT + plotH - (p.rttMs / maxRtt) * plotH;
            if (!penDown) { ctx.moveTo(x, y); penDown = true; }
            else ctx.lineTo(x, y);
          }
        });
        ctx.stroke();
        ctx.setLineDash([]);
      });

      // Hover tooltip
      canvas.onmousemove = (ev) => {
        const r = canvas.getBoundingClientRect();
        const mx = ev.clientX - r.left;
        if (mx < padL || mx > W - padR || !activeSeries.length) {
          document.getElementById('chart-tip').hidden = true;
          return;
        }
        const idxPt = Math.round(((mx - padL) / Math.max(1, plotW)) * Math.max(0, maxLen - 1));
        const lines = activeSeries.slice(0, 6).map(s => {
          const pts = s.stats.samples.slice(-60);
          const p = pts[Math.min(idxPt, pts.length - 1)];
          if (!p) return '';
          return `<div><b class="mono">${WB.esc(s.targetInput)}</b> · #${p.seq} · ${p.rttMs != null ? p.rttMs.toFixed(1) + ' ms' : '<span style="color:#ff8174">超时</span>'}</div>`;
        }).filter(Boolean);
        const tip = document.getElementById('chart-tip');
        if (!lines.length) { tip.hidden = true; return; }
        tip.innerHTML = lines.join('');
        tip.hidden = false;
        tip.style.left = Math.min(ev.clientX + 14, window.innerWidth - 240) + 'px';
        tip.style.top = Math.max(10, ev.clientY - 20) + 'px';
      };
      canvas.onmouseleave = () => { document.getElementById('chart-tip').hidden = true; };
      return;
    }

    // Mode: comparison / per-host baseline
    const hosts = filteredInImportOrder;
    if (legendEl) {
      legendEl.innerHTML = `
        <span class="row gap4"><i style="width:12px;height:2px;background:${signal};display:inline-block"></i>当前值</span>
        <span class="row gap4 muted"><i style="width:12px;height:2px;background:${refColor};display:inline-block"></i>${hasBaseline ? '起点参考' : '上次参考'}</span>
        <span class="muted">点击曲线可定位到列表主机</span>
      `;
    }
    if (!hosts.length) return;

    const getVal = (it, isRef) => {
      if (ui.comparisonMetric === 'loss') return isRef ? it.previousLossPercent : (it.stats.sent > 0 ? lossPct(it) : null);
      if (ui.comparisonMetric === 'avg') return isRef ? (hasBaseline ? it.baselineMeanMs : it.previousMeanMs) : it.stats.avgMs;
      return isRef ? (hasBaseline ? it.baselineLatestMs : it.previousLatestMs) : it.stats.lastMs;
    };

    const curVals = hosts.map(h => getVal(h, false));
    const refVals = hosts.map(h => getVal(h, true));
    const validNums = curVals.filter(v => v != null).concat(refVals.filter(v => v != null));
    const maxV = Math.max(ui.comparisonMetric === 'loss' ? 10 : 5, ...validNums) * 1.15;
    const sortedCur = curVals.filter(v => v != null).sort((a, b) => a - b);
    const p95 = quantile(sortedCur, 0.95);

    const padL = 42, padR = 14, padT = 14, padB = 20;
    const plotW = W - padL - padR, plotH = H - padT - padB;
    const xAt = (i) => padL + (hosts.length === 1 ? plotW / 2 : (i / (hosts.length - 1)) * plotW);
    const yAt = (v) => padT + plotH - (Math.min(v, maxV) / maxV) * plotH;

    // Grid
    ctx.strokeStyle = line; ctx.lineWidth = 1; ctx.font = '11px Consolas, monospace'; ctx.fillStyle = muted; ctx.textAlign = 'right';
    for (let g = 0; g <= 3; g++) {
      const y = padT + (plotH * g) / 3;
      ctx.beginPath(); ctx.moveTo(padL, y); ctx.lineTo(W - padR, y); ctx.stroke();
      const val = maxV * (1 - g / 3);
      ctx.fillText(val.toFixed(val < 10 ? 1 : 0) + (ui.comparisonMetric === 'loss' ? '%' : ''), padL - 5, y + 4);
    }

    // P95 dashed line
    if (p95 != null) {
      const py = yAt(p95);
      ctx.save();
      ctx.strokeStyle = muted; ctx.setLineDash([4, 4]);
      ctx.beginPath(); ctx.moveTo(padL, py); ctx.lineTo(W - padR, py); ctx.stroke();
      ctx.fillStyle = muted; ctx.textAlign = 'left';
      ctx.fillText(`P95 ${p95.toFixed(1)}`, padL + 4, Math.max(padT + 10, py - 4));
      ctx.restore();
    }

    // Reference line
    ctx.strokeStyle = refColor; ctx.lineWidth = 1.2;
    ctx.beginPath();
    let down = false;
    refVals.forEach((v, i) => {
      if (v == null) { down = false; return; }
      const x = xAt(i), y = yAt(v);
      if (!down) { ctx.moveTo(x, y); down = true; } else ctx.lineTo(x, y);
    });
    ctx.stroke();

    // Current line + soft area
    ctx.strokeStyle = signal; ctx.lineWidth = 1.8;
    ctx.beginPath();
    down = false;
    curVals.forEach((v, i) => {
      if (v == null) { down = false; return; }
      const x = xAt(i), y = yAt(v);
      if (!down) { ctx.moveTo(x, y); down = true; } else ctx.lineTo(x, y);
    });
    ctx.stroke();

    // Abnormal markers
    hosts.forEach((h, i) => {
      if (!isAbnormal(h)) return;
      const x = xAt(i);
      const v = curVals[i];
      if (v != null) {
        ctx.fillStyle = failure;
        ctx.beginPath(); ctx.arc(x, yAt(v), 3, 0, Math.PI * 2); ctx.fill();
      } else {
        const y = H - padB + 4;
        ctx.strokeStyle = failure; ctx.lineWidth = 1.5;
        ctx.beginPath(); ctx.moveTo(x - 3, y - 3); ctx.lineTo(x + 3, y + 3); ctx.moveTo(x + 3, y - 3); ctx.lineTo(x - 3, y + 3); ctx.stroke();
      }
    });

    canvas.onclick = (ev) => {
      const r = canvas.getBoundingClientRect();
      const mx = ev.clientX - r.left;
      const idx = Math.max(0, Math.min(hosts.length - 1, Math.round(((mx - padL) / Math.max(1, plotW)) * (hosts.length - 1))));
      const target = hosts[idx];
      if (!target) return;
      ui.selectedId = target.id;
      const snap = WB.state.ping;
      const disp = computeScopedAndDisplayed(snap).displayed;
      const rowIdx = disp.findIndex(x => x.id === target.id);
      if (rowIdx >= 0) {
        ui.scrollTop = Math.max(0, rowIdx * ROW_HEIGHT - 80);
        renderVirtualRows(disp, hasBaseline);
      }
    };
  }

  function openSampleDetails(item) {
    const snap = WB.state.ping;
    WB.openModal({
      title: `采样详情 · ${item.targetInput}`,
      narrow: true,
      bodyHtml: `
        <div class="col gap8">
          <div class="space-between small">
            <span class="muted">解析 IPv4：<b class="mono">${WB.esc(item.resolvedIP || '—')}</b></span>
            <span class="pill ${item.state === 'alive' ? 'healthy-soft' : isAbnormal(item) ? 'failure-soft' : ''}">${STATE_LABELS[item.state] || item.state}</span>
          </div>
          ${item.resolveError ? `<div class="banner error">${WB.esc(item.resolveError)}</div>` : ''}
          ${item.probeFailure ? `<div class="banner warning">${WB.esc(item.probeFailure)}</div>` : ''}
          <div class="small muted">
            累计：发送 <b class="mono">${item.stats.sent}</b> · 接收 <b class="mono">${item.stats.received}</b> · 丢包 <b class="mono">${lossPct(item).toFixed(1)}%</b>
            ${item.intervalSent != null ? `<br>起点后区间：发送 <b class="mono">${item.intervalSent}</b> · 接收 <b class="mono">${item.intervalReceived}</b>` : ''}
          </div>
          <div style="height:86px;border:1px solid var(--line);border-radius:8px;padding:6px;background:var(--paper)">
            <canvas id="spark-canvas" style="width:100%;height:100%;display:block"></canvas>
          </div>
          <div class="form-grid-2" style="grid-template-columns:repeat(5,1fr);text-align:center">
            ${[['最近', item.stats.lastMs], ['最小', item.stats.minMs], ['平均', item.stats.avgMs], ['最大', item.stats.maxMs], ['抖动', item.stats.stdDevMs]].map(([l, v]) => `
              <div style="background:var(--paper);border:1px solid var(--line);border-radius:7px;padding:6px 4px">
                <div class="tiny muted">${l}</div>
                <div class="mono strong small">${v != null ? v.toFixed(1) : '—'}</div>
              </div>`).join('')}
          </div>
        </div>
      `,
      footerHtml: `
        <button class="btn lined small" id="sd-mtr">路径追踪</button>
        <button class="btn lined small" id="sd-nmap">端口检测</button>
        <button class="btn lined small" id="sd-joint">综合诊断</button>
        <button class="btn primary small" id="sd-close">关闭</button>
      `,
      onMount: (m) => {
        m.querySelector('#sd-close').addEventListener('click', WB.closeModal);
        m.querySelector('#sd-mtr').addEventListener('click', () => { WB.closeModal(); WB.sendToTab('pingTop', 'mtr', item.targetInput, snap.selectedInterface); });
        m.querySelector('#sd-nmap').addEventListener('click', () => { WB.closeModal(); WB.sendToTab('pingTop', 'nmap', item.targetInput, snap.selectedInterface); });
        m.querySelector('#sd-joint').addEventListener('click', () => { WB.closeModal(); WB.sendToTab('pingTop', 'joint', item.targetInput, snap.selectedInterface); });
        // Draw 40-point sparkline
        const c = m.querySelector('#spark-canvas');
        const pts = (item.stats.samples || []).slice(-40);
        if (c && pts.length) {
          const dpr = window.devicePixelRatio || 1;
          const r = c.getBoundingClientRect();
          c.width = Math.round(r.width * dpr); c.height = Math.round(r.height * dpr);
          const ctx = c.getContext('2d'); ctx.scale(dpr, dpr);
          const maxV = Math.max(5, ...pts.map(p => p.rttMs || 0)) * 1.15;
          const cs = getComputedStyle(document.body);
          ctx.strokeStyle = cs.getPropertyValue('--signal').trim();
          ctx.lineWidth = 1.8;
          ctx.beginPath();
          let down = false;
          pts.forEach((p, i) => {
            const x = pts.length === 1 ? r.width / 2 : (i / (pts.length - 1)) * r.width;
            if (p.rttMs == null) {
              down = false;
              ctx.save(); ctx.fillStyle = cs.getPropertyValue('--failure').trim();
              ctx.fillRect(x - 2, r.height - 6, 4, 4); ctx.restore();
            } else {
              const y = r.height - 6 - (p.rttMs / maxV) * (r.height - 12);
              if (!down) { ctx.moveTo(x, y); down = true; } else ctx.lineTo(x, y);
            }
          });
          ctx.stroke();
        }
      }
    });
  }

  function openChecklistModal() {
    let text = '';
    let result = null;
    const renderBody = (m) => {
      const box = m.querySelector('#chk-result');
      if (!box) return;
      if (!result) { box.innerHTML = '<div class="muted small">粘贴目标或导入 TXT/CSV/TSV 后自动与当前监控列表比对。</div>'; return; }
      const snap = WB.state.ping;
      box.innerHTML = `
        <div class="row gap12 wrap small">
          <span>有效 <b class="mono">${result.validEntries}</b></span>
          <span class="healthy">匹配 <b class="mono">${result.matchedCount}</b></span>
          <span class="warning">未匹配 <b class="mono">${result.unmatchedCount}</b></span>
          <span class="muted">重复 <b class="mono">${result.duplicateCount}</b></span>
          <span class="failure">无效 <b class="mono">${result.invalidCount}</b></span>
        </div>
        ${result.quoteErrorCount > 0 ? `<div class="banner error">发现 ${result.quoteErrorCount} 处 CSV 引号格式错误，请修正后再操作。</div>` : ''}
        ${result.invalidExamples?.length ? `<div class="tiny muted">无效示例：${WB.esc(result.invalidExamples.join(', '))}</div>` : ''}
        <div class="row gap6 wrap" style="margin-top:6px">
          <button class="btn lined small" id="chk-scope" ${result.quoteErrorCount > 0 || result.matchedCount === 0 ? 'disabled' : ''}>仅显示匹配目标</button>
          <button class="btn lined small" id="chk-copy-unm" ${result.quoteErrorCount > 0 || result.unmatchedCount === 0 ? 'disabled' : ''}>复制未匹配 (${result.unmatchedCount})</button>
          <button class="btn primary small" id="chk-add-miss" ${result.quoteErrorCount > 0 || result.unmatchedCount === 0 || (snap.monitoring && !snap.globallyPaused) || snap.discovering ? 'disabled' : ''}>加入缺失目标</button>
          ${snap.monitoring && !snap.globallyPaused ? '<button class="btn lined small warning" id="chk-pause-now">暂停全部以补入</button>' : ''}
        </div>
      `;
      box.querySelector('#chk-scope')?.addEventListener('click', () => {
        ui.filter = 'all';
        ui.scope = { kind: 'checklist', label: `核对清单 (${result.matchedCount})`, value: null, matchedIds: result.matchedItemIds };
        WB.closeModal();
        render();
      });
      box.querySelector('#chk-copy-unm')?.addEventListener('click', () => WB.copyText(result.unmatchedTargets.join('\n'), '未匹配目标'));
      box.querySelector('#chk-pause-now')?.addEventListener('click', async () => {
        await WB.rpc('ping.pauseResume');
        renderBody(m);
      });
      box.querySelector('#chk-add-miss')?.addEventListener('click', async () => {
        const res = await WB.rpc('ping.addTargets', { text: result.unmatchedTargets.join('\n') });
        WB.toast(`已补入 ${res.added} 个缺失目标`);
        WB.closeModal();
      });
    };

    WB.openModal({
      title: '核对清单比对',
      bodyHtml: `
        <textarea class="textarea mono" id="chk-input" rows="7" placeholder="粘贴 Excel 列、TXT 或 CSV 清单…"></textarea>
        <div class="row gap8">
          <button class="btn lined small" id="chk-import-file">导入 TXT/CSV…</button>
          <button class="btn primary small" id="chk-run">开始比对</button>
        </div>
        <div id="chk-result" class="col gap8"></div>
      `,
      onMount: (m) => {
        const ta = m.querySelector('#chk-input');
        const doMatch = async () => {
          text = ta.value;
          result = await WB.rpc('ping.matchChecklist', { text });
          renderBody(m);
        };
        m.querySelector('#chk-run').addEventListener('click', doMatch);
        m.querySelector('#chk-import-file').addEventListener('click', async () => {
          const f = await WB.rpc('app.openTextFile', { title: '导入核对清单' });
          if (!f.cancelled && f.text) { ta.value = f.text; await doMatch(); }
        });
        renderBody(m);
      }
    });
  }

  async function openHandoverModal(displayed) {
    const filterNames = { all: '全部', online: '只看连通', clean: '零丢包', review: '待复核', abnormal: '只看异常' };
    const ho = await WB.rpc('ping.buildHandover', {
      displayedIds: displayed.map(i => i.id),
      scopeDescription: ui.scope.label,
      filterDescription: filterNames[ui.filter] || '全部'
    });
    WB.openModal({
      title: '上线核对交接单（已冻结当前筛选快照）',
      bodyHtml: `
        <div class="form-grid-2" style="grid-template-columns:repeat(4,1fr);text-align:center">
          <div class="joint-metric-box"><div class="tiny muted">总数</div><div class="mono strong">${ho.totalCount}</div></div>
          <div class="joint-metric-box"><div class="tiny muted">连通</div><div class="mono strong healthy">${ho.onlineCount}</div></div>
          <div class="joint-metric-box"><div class="tiny muted">零丢包</div><div class="mono strong healthy">${ho.cleanCount}</div></div>
          <div class="joint-metric-box"><div class="tiny muted">待复核</div><div class="mono strong warning">${ho.reviewCount}</div></div>
        </div>
        <pre class="textarea mono small selectable" style="margin:0;max-height:190px;overflow:auto;white-space:pre-wrap">${WB.esc(ho.summaryText)}</pre>
        <div class="row gap6 wrap">
          <button class="btn lined small" id="ho-copy-sum">复制交接摘要</button>
          <button class="btn lined small" id="ho-copy-online" ${!ho.onlineIPs.length ? 'disabled' : ''}>复制连通 IP (${ho.onlineIPs.length})</button>
          <button class="btn lined small" id="ho-copy-clean" ${!ho.cleanTargets.length ? 'disabled' : ''}>复制零丢包 (${ho.cleanTargets.length})</button>
          <button class="btn lined small" id="ho-copy-review" ${!ho.reviewTargets.length ? 'disabled' : ''}>复制待复核 (${ho.reviewTargets.length})</button>
        </div>
      `,
      footerHtml: `
        <button class="btn lined small" id="ho-save-grp" ${!ho.rows.length ? 'disabled' : ''}>存为目标组</button>
        <button class="btn lined small" id="ho-export-tsv">导出 Excel TSV…</button>
        <button class="btn primary small" id="ho-done">关闭</button>
      `,
      onMount: (m) => {
        m.querySelector('#ho-done').addEventListener('click', WB.closeModal);
        m.querySelector('#ho-copy-sum').addEventListener('click', () => WB.copyText(ho.summaryText, '交接摘要'));
        m.querySelector('#ho-copy-online').addEventListener('click', () => WB.copyText(ho.onlineIPs.join('\n'), '连通 IP'));
        m.querySelector('#ho-copy-clean').addEventListener('click', () => WB.copyText(ho.cleanTargets.join('\n'), '零丢包名单'));
        m.querySelector('#ho-copy-review').addEventListener('click', () => WB.copyText(ho.reviewTargets.join('\n'), '待复核名单'));
        m.querySelector('#ho-export-tsv').addEventListener('click', async () => {
          const r = await WB.rpc('app.saveFile', {
            title: '导出交接单 TSV',
            defaultName: `上线交接单-${Date.now()}.tsv`,
            filter: 'TSV 表格 (*.tsv)|*.tsv|文本文件 (*.txt)|*.txt',
            content: ho.tsvText,
            utf8Bom: true
          });
          if (r.saved) WB.toast('已导出交接单 TSV');
        });
        m.querySelector('#ho-save-grp').addEventListener('click', async () => {
          const name = await WB.promptModal({ title: '保存筛选结果为目标组', label: '目标组名称', placeholder: '例如：上线待复核批次' });
          if (name && name.trim()) {
            await WB.rpc('ping.saveGroup', { name: name.trim(), targets: ho.rows.map(r => r.target) });
            WB.toast(`已保存目标组「${name.trim()}」`);
          }
        });
      }
    });
  }

  async function openDiscoverDialog() {
    const cidr = await WB.promptModal({
      title: '发现在线主机',
      label: '输入 IPv4 网段（CIDR，最大支持 /22）',
      value: ui.discoverCidr || '192.168.1.0/24',
      placeholder: '例如 192.168.1.0/24',
      confirmLabel: '开始发现',
      hint: '使用 Windows 原生免管理员 ICMP 探测并追加在线主机到列表。'
    });
    if (!cidr || !cidr.trim()) return;
    ui.discoverCidr = cidr.trim();
    const res = await WB.rpc('ping.startDiscovery', { cidr: ui.discoverCidr });
    if (res.error) WB.toast(res.error);
    else WB.toast(`在线主机发现完成，共发现 ${res.discovered} 台`);
  }

  function bindEvents(snap, scoped, filteredInImportOrder, displayed, hasBaseline, chartMode) {
    const root = document.getElementById('pane-pingTop');

    root.querySelector('#pt-toggle-side')?.addEventListener('click', () => {
      if (window.innerWidth >= 1040) ui.sidebarOpen = !ui.sidebarOpen;
      else ui.drawerOpen = !ui.drawerOpen;
      render();
    });
    root.querySelector('#pt-scrim')?.addEventListener('click', () => { ui.drawerOpen = false; render(); });

    root.querySelectorAll('[data-pt-scope]').forEach(b => b.addEventListener('click', () => {
      const k = b.dataset.ptScope;
      ui.scope = k === 'checked' ? { kind: 'checked', label: '已勾选对比', value: null, matchedIds: null } : { kind: 'all', label: '全部目标', value: null, matchedIds: null };
      ui.chartModeOverride = null; ui.drawerOpen = false; render();
    }));

    root.querySelectorAll('[data-pt-subnet]').forEach(b => b.addEventListener('click', () => {
      ui.scope = { kind: 'subnet', label: b.dataset.ptSubnet, value: b.dataset.ptSubnet, matchedIds: null };
      ui.chartModeOverride = null; ui.drawerOpen = false; render();
    }));

    root.querySelectorAll('[data-pt-group]').forEach(el => {
      el.addEventListener('click', async (e) => {
        if (e.target.closest('[data-grp-menu]')) return;
        const gid = el.dataset.ptGroup;
        const grp = (snap.groups || []).find(g => g.id === gid);
        if (!grp) return;
        ui.scope = { kind: 'group', label: grp.name, value: grp.id, matchedIds: null };
        ui.chartModeOverride = null; ui.drawerOpen = false;
        // Auto-append missing members when idle or globally paused (matching macOS spec)
        if ((!snap.monitoring || snap.globallyPaused) && !snap.discovering) {
          await WB.rpc('ping.loadGroup', { id: grp.id });
        } else {
          render();
        }
      });
      el.addEventListener('contextmenu', (e) => { e.preventDefault(); openGroupMenu(e.clientX, e.clientY, el.dataset.ptGroup); });
    });

    root.querySelectorAll('[data-grp-menu]').forEach(b => b.addEventListener('click', (e) => {
      e.stopPropagation();
      const r = b.getBoundingClientRect();
      openGroupMenu(r.left, r.bottom + 4, b.dataset.grpMenu);
    }));

    function openGroupMenu(x, y, gid) {
      const grp = (snap.groups || []).find(g => g.id === gid);
      if (!grp) return;
      WB.showContextMenu(x, y, [
        { label: '载入并追加到列表', onClick: async () => { await WB.rpc('ping.loadGroup', { id: gid }); WB.toast(`已载入「${grp.name}」`); } },
        {
          label: '重命名目标组…',
          onClick: async () => {
            const name = await WB.promptModal({ title: '重命名常用目标组', label: '新名称', value: grp.name });
            if (name && name.trim()) {
              try { await WB.rpc('ping.renameGroup', { id: gid, name: name.trim() }); }
              catch (err) { WB.toast(err.message); }
            }
          }
        },
        {
          label: '删除目标组', danger: true,
          onClick: async () => {
            const ok = await WB.confirmModal({ title: '删除目标组', message: `确认删除本地保存的目标组「${grp.name}」吗？（不会移除当前监控列表中的目标）`, confirmLabel: '删除', danger: true });
            if (ok) {
              if (ui.scope.kind === 'group' && ui.scope.value === gid) ui.scope = { kind: 'all', label: '全部目标', value: null, matchedIds: null };
              await WB.rpc('ping.deleteGroup', { id: gid });
            }
          }
        }
      ]);
    }

    const saveCurrentAsGroup = async () => {
      const name = await WB.promptModal({ title: '保存常用目标组', label: '目标组名称（按导入顺序保存全部目标）', placeholder: '例如：核心链路' });
      if (name && name.trim()) {
        try { await WB.rpc('ping.saveGroup', { name: name.trim() }); }
        catch (err) { WB.toast(err.message); }
      }
    };
    root.querySelector('#pt-add-group')?.addEventListener('click', saveCurrentAsGroup);
    root.querySelector('#pt-save-group-btn')?.addEventListener('click', saveCurrentAsGroup);

    // Action bar
    root.querySelector('#pt-start-pause')?.addEventListener('click', () => {
      if (snap.monitoring) WB.rpc('ping.pauseResume');
      else WB.rpc('ping.start');
    });
    root.querySelector('#pt-stop')?.addEventListener('click', () => WB.rpc('ping.stop'));
    root.querySelector('#pt-paste')?.addEventListener('click', async () => {
      const res = await WB.rpc('ping.importClipboard');
      if (res.message) WB.toast(res.message);
      else WB.toast(res.added > 0 ? `已加入 ${res.added} 个目标` : '剪贴板中没有新目标');
    });
    root.querySelector('#pt-stop-disc')?.addEventListener('click', () => WB.rpc('ping.stopDiscovery'));

    const togglePop = (name) => (e) => { e.stopPropagation(); ui.openPopover = ui.openPopover === name ? null : name; render(); };
    root.querySelector('#pt-open-add')?.addEventListener('click', togglePop('add'));
    root.querySelector('#pt-open-export')?.addEventListener('click', togglePop('export'));
    root.querySelector('#pt-open-settings')?.addEventListener('click', togglePop('settings'));
    root.querySelector('#pt-open-criteria')?.addEventListener('click', togglePop('criteria'));
    root.querySelector('#pt-open-rej')?.addEventListener('click', togglePop('rejected'));
    root.querySelector('#pt-add-pop')?.addEventListener('click', e => e.stopPropagation());
    root.querySelector('#pt-settings-pop')?.addEventListener('click', e => e.stopPropagation());

    root.querySelector('#pt-baseline-btn')?.addEventListener('click', (e) => {
      e.stopPropagation();
      if (!hasBaseline) WB.rpc('ping.markBaseline');
      else { ui.openPopover = ui.openPopover === 'baseline' ? null : 'baseline'; render(); }
    });
    root.querySelector('#pt-mark-baseline')?.addEventListener('click', () => { ui.openPopover = null; WB.rpc('ping.markBaseline'); });
    root.querySelector('#pt-clear-baseline')?.addEventListener('click', () => { ui.openPopover = null; WB.rpc('ping.clearBaseline'); });

    root.querySelector('#pt-clear-stats')?.addEventListener('click', async () => {
      const ok = await WB.confirmModal({ title: '清零统计', message: '将清零全部目标（含被筛选隐藏的目标）的延迟与丢包统计，保留目标列表。确认清零吗？', confirmLabel: '清零统计' });
      if (ok) await WB.rpc('ping.clearStats');
    });
    root.querySelector('#pt-clear-all')?.addEventListener('click', async () => {
      const ok = await WB.confirmModal({ title: '清空目标列表', message: '将停止监控并移除全部目标与采样数据。确认清空吗？', confirmLabel: '清空列表', danger: true });
      if (ok) {
        ui.scope = { kind: 'all', label: '全部目标', value: null, matchedIds: null };
        ui.chartVisible = false;
        await WB.rpc('ping.clearAll');
      }
    });

    // Empty state & add popover controls
    const bindEditorActions = (taId, addId, fileId, discId, pasteId) => {
      const ta = root.querySelector(taId);
      if (ta) ta.addEventListener('input', e => { ui.editorDraft = e.target.value; });
      root.querySelector(addId)?.addEventListener('click', async () => {
        if (!ui.editorDraft.trim()) return;
        await WB.rpc('ping.addTargets', { text: ui.editorDraft });
        ui.editorDraft = ''; ui.openPopover = null; render();
      });
      root.querySelector(fileId)?.addEventListener('click', async () => {
        ui.openPopover = null;
        const f = await WB.rpc('app.openTextFile', { title: '导入目标清单文件' });
        if (!f.cancelled && f.text) await WB.rpc('ping.addTargets', { text: f.text });
      });
      root.querySelector(discId)?.addEventListener('click', () => { ui.openPopover = null; openDiscoverDialog(); });
      root.querySelector(pasteId)?.addEventListener('click', async () => { await WB.rpc('ping.importClipboard'); });
    };
    bindEditorActions('#pt-empty-editor', '#pt-empty-add', '#pt-empty-file', '#pt-empty-disc', '#pt-empty-paste');
    bindEditorActions('#pt-pop-editor', '#pt-pop-submit', '#pt-pop-file', '#pt-pop-disc', null);

    // Settings
    root.querySelector('#pt-opt-interval')?.addEventListener('change', e => WB.rpc('ping.updateSettings', { probeIntervalSeconds: Number(e.target.value) }));
    root.querySelector('#pt-opt-cap')?.addEventListener('change', e => WB.rpc('ping.updateSettings', { bufferCapacity: Number(e.target.value) }));
    root.querySelector('#pt-opt-iface')?.addEventListener('change', e => WB.rpc('ping.updateSettings', { selectedInterface: e.target.value || null }));

    // Export
    root.querySelectorAll('[data-pt-export]').forEach(b => b.addEventListener('click', async () => {
      ui.openPopover = null;
      const r = await WB.rpc('ping.exportReport', { format: b.dataset.ptExport, displayedIds: displayed.map(i => i.id) });
      if (r.saved) WB.toast('已导出报告：' + r.path);
    }));

    // Filters & acceptance actions
    root.querySelectorAll('[data-pt-filter]').forEach(b => b.addEventListener('click', () => {
      ui.filter = b.dataset.ptFilter; ui.scrollTop = 0; render();
    }));
    root.querySelector('#pt-checklist-btn')?.addEventListener('click', openChecklistModal);
    root.querySelector('#pt-handover-btn')?.addEventListener('click', () => openHandoverModal(displayed));
    root.querySelector('#pt-copy-online')?.addEventListener('click', () => {
      const seen = new Set();
      const ips = [];
      for (const it of displayed) {
        if (!isOnline(it)) continue;
        const ip = it.resolvedIP || it.targetInput;
        if (ipToNum(ip) >= 0 && !seen.has(ip)) { seen.add(ip); ips.push(ip); }
      }
      if (!ips.length) WB.toast('当前结果中没有连通的 IPv4');
      else WB.copyText(ips.join('\n'), ` ${ips.length} 个连通 IP`);
    });

    // List tools
    root.querySelector('#pt-clear-scope')?.addEventListener('click', () => {
      ui.scope = { kind: 'all', label: '全部目标', value: null, matchedIds: null };
      ui.chartModeOverride = null; render();
    });
    root.querySelector('#pt-toggle-chart')?.addEventListener('click', () => { ui.chartVisible = !ui.chartVisible; render(); });
    root.querySelectorAll('[data-chart-mode]').forEach(b => b.addEventListener('click', () => {
      ui.chartModeOverride = b.dataset.chartMode; render();
    }));
    root.querySelectorAll('[data-comp-metric]').forEach(b => b.addEventListener('click', () => {
      ui.comparisonMetric = b.dataset.compMetric; render();
    }));
    root.querySelector('#pt-search')?.addEventListener('input', e => {
      ui.search = e.target.value; ui.scrollTop = 0; render();
      const inp = document.getElementById('pt-search');
      if (inp) { inp.focus(); inp.setSelectionRange(inp.value.length, inp.value.length); }
    });
    root.querySelector('#pt-sort')?.addEventListener('change', e => { ui.sortCol = e.target.value; render(); });
    root.querySelectorAll('[data-sort]').forEach(b => b.addEventListener('click', () => {
      if (ui.sortCol === b.dataset.sort) ui.sortAsc = !ui.sortAsc;
      else { ui.sortCol = b.dataset.sort; ui.sortAsc = true; }
      render();
    }));
    root.querySelector('#pt-chk-all')?.addEventListener('click', () => {
      const allChecked = displayed.length > 0 && displayed.every(i => i.checked);
      WB.rpc('ping.setHostsChecked', { ids: displayed.map(i => i.id), checked: !allChecked });
    });

    // Virtual scrolling listener
    const vp = root.querySelector('#pt-viewport');
    if (vp) {
      vp.addEventListener('scroll', () => {
        ui.scrollTop = vp.scrollTop;
        renderVirtualRows(displayed, hasBaseline);
      });
    }
  }

  document.addEventListener('click', () => {
    if (ui.openPopover) { ui.openPopover = null; if (WB.state.activeTab === 'pingTop') render(); }
  });

  WB.state.renderers.pingTopSetFilter = (f) => { ui.filter = f || 'all'; };
  WB.registerTab('pingTop', render);
})();
