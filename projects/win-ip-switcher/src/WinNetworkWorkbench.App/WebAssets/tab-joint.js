(() => {
  const ui = {
    openPopover: null, // options | send | export
    expandedCollapsedGroups: new Set(),
    contextOpen: false
  };

  function stepBadge(status) {
    const map = {
      pending: ['待执行', ''],
      running: ['采集中…', 'accent-soft'],
      completed: ['完成', 'healthy-soft'],
      failed: ['失败', 'failure-soft'],
      cancelled: ['已取消', 'warning-soft']
    };
    const [t, c] = map[status] || [status, ''];
    return `<span class="pill ${c}">${t}</span>`;
  }

  // Collapse >=3 consecutive unanswered hops (or entire unanswered trace), matching macOS JointTraceCollapse
  function buildCollapsedHops(hops) {
    if (!hops || !hops.length) return [];
    const allBlank = hops.every(h => !h.address);
    if (allBlank) {
      return [{ type: 'collapsed', key: 'all', from: hops[0].hop, to: hops[hops.length - 1].hop, rows: hops }];
    }
    const out = [];
    let i = 0;
    while (i < hops.length) {
      if (!hops[i].address) {
        let j = i;
        while (j < hops.length && !hops[j].address) j++;
        const len = j - i;
        if (len >= 3) {
          out.push({ type: 'collapsed', key: `${hops[i].hop}-${hops[j - 1].hop}`, from: hops[i].hop, to: hops[j - 1].hop, rows: hops.slice(i, j) });
        } else {
          for (let k = i; k < j; k++) out.push({ type: 'hop', row: hops[k] });
        }
        i = j;
      } else {
        out.push({ type: 'hop', row: hops[i] });
        i++;
      }
    }
    return out;
  }

  function render() {
    const root = document.getElementById('pane-joint');
    const snap = WB.state.joint;
    if (!snap) return;

    const diagIfaces = WB.state.net?.diagnosticInterfaces || [];
    const collapsed = buildCollapsedHops(snap.hops || []);
    const hasEvidence = !!(snap.pingStats || (snap.hops && snap.hops.length) || snap.portResult || snap.conclusion);

    root.innerHTML = `
      <div class="diag-scroll">
        <div class="diag-page">
          <div class="space-between wrap">
            <div class="row gap8">
              <h1 class="page-title">综合诊断</h1>
              <span class="pill ${snap.running ? 'healthy-soft' : ''}">${snap.running ? '诊断采集中…' : '就绪'}</span>
              ${snap.resolvedIP ? `<span class="mono tiny muted">解析 IP：${WB.esc(snap.resolvedIP)}</span>` : ''}
            </div>
            <div class="row gap6">
              <div class="popover-anchor">
                <button class="btn lined small" id="jt-opt-btn">${window.WB_ICONS.svg('settings', 13)} 参数</button>
                ${ui.openPopover === 'options' ? `
                  <div class="popover-menu right wide" id="jt-opt-pop">
                    <div class="menu-section">诊断参数</div>
                    <div class="col gap8" style="padding:4px 6px">
                      <div class="field-group">
                        <label>出接口</label>
                        <select class="select small" id="jt-iface">
                          <option value="" ${!snap.selectedInterface ? 'selected' : ''}>系统自动选路</option>
                          ${diagIfaces.map(i => `<option value="${WB.esc(i.name)}" ${snap.selectedInterface === i.name ? 'selected' : ''}>${WB.esc(i.displayName)} (${WB.esc(i.iPv4Address || i.ipv4Address)})</option>`).join('')}
                        </select>
                      </div>
                    </div>
                  </div>` : ''}
              </div>

              <div class="popover-anchor">
                <button class="btn lined small" id="jt-send-btn" ${!snap.targetInput ? 'disabled' : ''}>${window.WB_ICONS.svg('send', 13)} 发送到 ▾</button>
                ${ui.openPopover === 'send' ? `
                  <div class="popover-menu right">
                    <button class="menu-item" data-jt-send="pingTop">批量 Ping</button>
                    <button class="menu-item" data-jt-send="mtr">路径追踪</button>
                    <button class="menu-item" data-jt-send="nmap">端口检测</button>
                  </div>` : ''}
              </div>

              <div class="popover-anchor">
                <button class="btn lined small" id="jt-exp-btn" ${!hasEvidence ? 'disabled' : ''}>${window.WB_ICONS.svg('download', 13)} 导出与复核</button>
                ${ui.openPopover === 'export' ? `
                  <div class="popover-menu right xl" id="jt-exp-pop">
                    <div class="menu-section">导出综合诊断报告</div>
                    <div class="row gap6" style="padding:4px 6px">
                      <button class="btn lined small grow" data-jt-export="md">Markdown</button>
                      <button class="btn lined small grow" data-jt-export="json">JSON</button>
                      <button class="btn lined small grow" data-jt-export="csv">CSV</button>
                    </div>
                    ${snap.equivalentCommands?.length ? `
                      <div class="menu-sep"></div>
                      <div class="menu-section">组合复核命令</div>
                      <div class="col gap6" style="padding:4px 6px">
                        <pre class="mono tiny selectable" style="margin:0;background:var(--paper);padding:7px 8px;border-radius:6px;border:1px solid var(--line);white-space:pre-wrap">${WB.esc(snap.equivalentCommands.join('\n'))}</pre>
                        <button class="btn lined tiny" id="jt-copy-cmds">复制全部命令</button>
                      </div>` : ''}
                  </div>` : ''}
              </div>
            </div>
          </div>

          <div class="card row gap8 wrap">
            <input class="input mono grow" id="jt-target" value="${WB.esc(snap.targetInput)}" placeholder="输入单个 IPv4 或域名" ${snap.running ? 'disabled' : ''}>
            <input class="input mono" id="jt-ports" style="width:210px" value="${WB.esc(snap.portSpec)}" placeholder="关键端口，如 22,443,10050" ${snap.running ? 'disabled' : ''}>
            ${snap.running
              ? `<button class="btn danger-fill" id="jt-stop">${window.WB_ICONS.svg('stop', 13)} 停止</button>`
              : `<button class="btn primary" id="jt-start">${window.WB_ICONS.svg('play', 13)} 开始诊断</button>`}
          </div>

          ${snap.errorMessage ? `<div class="banner error"><span>${WB.esc(snap.errorMessage)}</span></div>` : ''}

          <div class="joint-steps">
            ${[
              ['1. 连通性', snap.reachabilityStep],
              ['2. 路径', snap.pathStep],
              ['3. 端口', snap.portStep],
              ['4. 综合结论', snap.conclusionStep]
            ].map(([name, st]) => `
              <div class="joint-step ${st}">
                <span class="strong small grow">${name}</span>
                ${stepBadge(st)}
              </div>`).join('')}
          </div>

          ${snap.conclusion ? `
            <div class="card elevated joint-conclusion col gap6">
              <div class="card-title" style="margin:0">综合结论</div>
              <div style="font-size:14.5px;font-weight:600">${WB.esc(snap.conclusion.overallSummary)}</div>
            </div>` : ''}

          ${snap.pingStats ? `
            <div class="card col gap8">
              <div class="space-between">
                <span class="card-title" style="margin:0">连通性与抖动</span>
                <span class="pill ${snap.pingStats.received === 0 ? 'failure-soft' : snap.pingStats.received < snap.pingStats.sent ? 'warning-soft' : 'healthy-soft'}">
                  ${snap.pingStats.received}/${snap.pingStats.sent} 响应 · 丢包 ${snap.pingStats.sent > 0 ? (((snap.pingStats.sent - snap.pingStats.received) * 100) / snap.pingStats.sent).toFixed(1) : '0.0'}%
                </span>
              </div>
              <div class="joint-ping-grid">
                ${[['最小', snap.pingStats.minMs], ['平均', snap.pingStats.avgMs], ['最大', snap.pingStats.maxMs], ['抖动 (StdDev)', snap.pingStats.stdDevMs]].map(([l, v]) => `
                  <div class="joint-metric-box">
                    <div class="tiny muted">${l}</div>
                    <div class="big mono">${v != null ? v.toFixed(1) : '—'}<span class="tiny muted"> ms</span></div>
                  </div>`).join('')}
              </div>
              ${snap.conclusion ? `<div class="small muted">${WB.esc(snap.conclusion.reachabilityLayer)}</div>` : ''}
            </div>` : ''}

          ${(snap.hops?.length || snap.portResult) ? `
            <div class="joint-evidence-grid">
              <div class="card col gap8">
                <div class="space-between">
                  <span class="card-title" style="margin:0">IP 路径（5 轮逐跳采样）</span>
                  ${snap.pathDiagnosis ? `<span class="tiny muted">${WB.esc(snap.pathDiagnosis.title)}</span>` : ''}
                </div>
                ${!snap.hops || snap.hops.length === 0 ? '<div class="muted small">暂无路径数据</div>' : `
                  <table class="diag-table">
                    <thead><tr><th>跳数</th><th>地址</th><th class="r">丢包</th><th class="r">平均 ms</th></tr></thead>
                    <tbody>
                      ${collapsed.map(entry => {
                        if (entry.type === 'collapsed' && !ui.expandedCollapsedGroups.has(entry.key)) {
                          return `<tr><td colspan="4" style="padding:6px">
                            <button class="collapse-row-btn" data-expand-hop="${WB.esc(entry.key)}">
                              第 ${entry.from}–${entry.to} 跳 · 均无回应（点击展开全部 ${entry.rows.length} 跳）
                            </button>
                          </td></tr>`;
                        }
                        const rows = entry.type === 'collapsed' ? entry.rows : [entry.row];
                        return rows.map(h => `
                          <tr>
                            <td class="mono">${h.hop}${h.isTarget ? ' ⚑' : ''}</td>
                            <td class="mono">${h.address ? `${WB.esc(h.address)} <span class="tiny muted">${WB.esc(h.scopeLabel || '')}</span>` : '<span class="muted">*</span>'}</td>
                            <td class="r mono">${h.lossPercent != null ? h.lossPercent.toFixed(1) + '%' : '—'}</td>
                            <td class="r mono">${h.avgMs != null ? h.avgMs.toFixed(1) : '—'}</td>
                          </tr>`).join('');
                      }).join('')}
                    </tbody>
                  </table>`}
                ${snap.conclusion ? `<div class="small muted">${WB.esc(snap.conclusion.pathLayer)}</div>` : ''}
              </div>

              <div class="card col gap8">
                <div class="space-between">
                  <span class="card-title" style="margin:0">端口证据</span>
                  ${snap.portResult ? `<span class="pill ${snap.portResult.status === '在线' ? 'healthy-soft' : 'warning-soft'}">${WB.esc(snap.portResult.status)}</span>` : ''}
                </div>
                ${!snap.portResult || !snap.portResult.ports?.length ? '<div class="muted small">未采集到目标端口状态</div>' : `
                  <table class="diag-table">
                    <thead><tr><th>端口</th><th>状态</th><th>服务</th><th>依据</th></tr></thead>
                    <tbody>
                      ${snap.portResult.ports.map(p => `
                        <tr>
                          <td class="mono strong">${p.port}/${WB.esc(p.protocol)}</td>
                          <td><span class="pill ${p.state === 'open' ? 'healthy-soft' : p.state === 'closed' ? 'failure-soft' : 'warning-soft'}">${WB.esc(p.stateRaw)}</span></td>
                          <td class="mono small">${WB.esc(p.service || '—')}</td>
                          <td class="mono tiny muted">${WB.esc(p.reason || '—')}</td>
                        </tr>`).join('')}
                    </tbody>
                  </table>`}
                ${snap.conclusion ? `<div class="small muted">${WB.esc(snap.conclusion.serviceLayer)}</div>` : ''}
              </div>
            </div>` : ''}

          ${snap.capturedContext ? `
            <div class="card">
              <button class="btn ghost small full-width space-between" id="jt-ctx-toggle" style="padding:0 4px">
                <span class="strong">本机网络与采集上下文</span>
                <span class="muted">${ui.contextOpen ? '收起 ▲' : '展开 ▾'}</span>
              </button>
              ${ui.contextOpen ? `
                <div class="col gap6 small muted" style="margin-top:8px;padding-top:8px;border-top:1px solid var(--line)">
                  <div>采集时间：<span class="mono">${WB.formatDateTime(snap.capturedContext.capturedAt)}</span></div>
                  <div>默认出口：${WB.esc(snap.capturedContext.defaultExit?.interfaceAlias || snap.capturedContext.defaultExit?.kind || '—')}</div>
                  <div>接口设置：${WB.esc(snap.selectedInterface || '系统自动选路')}</div>
                  <div>活动隧道：${(snap.capturedContext.tunnels || []).map(t => `${t.name}(${t.iPv4Address || t.ipv4Address})`).join(', ') || '暂无'}</div>
                </div>` : ''}
            </div>` : ''}

          ${snap.conclusion ? `
            <div class="card col gap6">
              <div class="card-title" style="margin:0">误判核对提示</div>
              ${(snap.conclusion.falsePositiveChecks || []).map(c => `<div class="small muted">• ${WB.esc(c)}</div>`).join('')}
              <div class="tiny muted" style="margin-top:4px;padding-top:8px;border-top:1px solid var(--line)">
                工具输出仅为证据拼图，未验证边界说明：ICMP 无响应不等同主机断电，单跳丢包不等同端到端故障，端口状态需结合 ACL/防火墙、服务监听与回程路由综合核实。
              </div>
            </div>` : ''}
        </div>
      </div>
    `;

    bindEvents(snap);
  }

  function bindEvents(snap) {
    const root = document.getElementById('pane-joint');
    const toggle = (k) => (e) => { e.stopPropagation(); ui.openPopover = ui.openPopover === k ? null : k; render(); };

    root.querySelector('#jt-opt-btn')?.addEventListener('click', toggle('options'));
    root.querySelector('#jt-send-btn')?.addEventListener('click', toggle('send'));
    root.querySelector('#jt-exp-btn')?.addEventListener('click', toggle('export'));
    root.querySelector('#jt-opt-pop')?.addEventListener('click', e => e.stopPropagation());
    root.querySelector('#jt-exp-pop')?.addEventListener('click', e => e.stopPropagation());

    root.querySelector('#jt-iface')?.addEventListener('change', e => WB.rpc('joint.updateInputs', { selectedInterface: e.target.value || null }));
    root.querySelectorAll('[data-jt-send]').forEach(b => b.addEventListener('click', () => {
      ui.openPopover = null;
      WB.sendToTab('joint', b.dataset.jtSend, snap.targetInput, snap.selectedInterface);
    }));
    root.querySelectorAll('[data-jt-export]').forEach(b => b.addEventListener('click', async () => {
      ui.openPopover = null;
      const r = await WB.rpc('joint.exportReport', { format: b.dataset.jtExport });
      if (r.saved) WB.toast('已导出报告：' + r.path);
    }));
    root.querySelector('#jt-copy-cmds')?.addEventListener('click', () => WB.copyText((snap.equivalentCommands || []).join('\n'), '复核命令'));

    const startDiag = async () => {
      const tVal = root.querySelector('#jt-target')?.value ?? snap.targetInput;
      const pVal = root.querySelector('#jt-ports')?.value ?? snap.portSpec;
      ui.expandedCollapsedGroups.clear();
      await WB.rpc('joint.updateInputs', { targetInput: tVal, portSpec: pVal });
      await WB.rpc('joint.start');
    };
    root.querySelector('#jt-target')?.addEventListener('keydown', e => { if (e.key === 'Enter') startDiag(); });
    root.querySelector('#jt-start')?.addEventListener('click', startDiag);
    root.querySelector('#jt-stop')?.addEventListener('click', () => WB.rpc('joint.stop'));

    root.querySelectorAll('[data-expand-hop]').forEach(b => b.addEventListener('click', () => {
      ui.expandedCollapsedGroups.add(b.dataset.expandHop);
      render();
    }));
    root.querySelector('#jt-ctx-toggle')?.addEventListener('click', () => { ui.contextOpen = !ui.contextOpen; render(); });
  }

  document.addEventListener('click', () => {
    if (ui.openPopover) { ui.openPopover = null; if (WB.state.activeTab === 'joint') render(); }
  });

  WB.registerTab('joint', render);
})();
