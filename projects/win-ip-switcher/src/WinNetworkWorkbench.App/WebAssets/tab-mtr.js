(() => {
  const ui = {
    targetDraft: '',
    roundMode: '100', // '100' | 'continuous' | 'custom'
    customRounds: '30',
    openPopover: null // options | send | export
  };

  function isDomainTarget(raw) {
    const s = (raw || '').trim().replace(/\.$/, '');
    if (!s || s.startsWith('-')) return false;
    if (/^\d+\.\d+\.\d+\.\d+$/.test(s)) return false;
    return /^[A-Za-z0-9.-]+$/.test(s) && /[A-Za-z]/.test(s.split('.').pop() || '');
  }

  function diagBadge(sev) {
    const map = {
      healthy: ['路径平稳', 'healthy-soft'],
      rateLimitedIntermediate: ['中间跳疑似限速', 'accent-soft'],
      pathDegraded: ['路径劣化', 'failure-soft'],
      targetUnreachable: ['终点无应答', 'failure-soft'],
      partialBlind: ['证据待核对', 'warning-soft']
    };
    const [t, c] = map[sev] || [sev, ''];
    return `<span class="pill ${c}">${t}</span>`;
  }

  function render() {
    const root = document.getElementById('pane-mtr');
    const snap = WB.state.mtr;
    if (!snap) return;

    if (!ui.targetDraft && snap.targetInput) ui.targetDraft = snap.targetInput;
    const diagIfaces = WB.state.net?.diagnosticInterfaces || [];
    const tunnels = WB.state.net?.tunnels || [];
    const selectedOpt = diagIfaces.find(i => i.name === snap.selectedInterface);
    const showClash = isDomainTarget(ui.targetDraft || snap.targetInput);
    const maxWorst = Math.max(10, ...(snap.hops || []).map(h => h.worstMs || h.avgMs || h.discoveryMs || 0));

    root.innerHTML = `
      <div class="diag-scroll">
        <div class="diag-page">
          <div class="space-between wrap">
            <div class="row gap8">
              <h1 class="page-title">路径追踪</h1>
              <span class="pill ${snap.running ? 'healthy-soft' : ''}">${WB.esc(snap.phase || '就绪')}</span>
              ${snap.currentRound > 0 ? `<span class="mono tiny muted">第 ${snap.currentRound}${snap.roundLimit ? '/' + snap.roundLimit : ''} 轮</span>` : ''}
            </div>
            <div class="row gap6">
              <div class="popover-anchor">
                <button class="btn lined small" id="mtr-opt-btn">${window.WB_ICONS.svg('settings', 13)} 参数</button>
                ${ui.openPopover === 'options' ? `
                  <div class="popover-menu right wide" id="mtr-opt-pop">
                    <div class="menu-section">追踪参数</div>
                    <div class="col gap10" style="padding:4px 6px">
                      <div class="field-group">
                        <label>出接口</label>
                        <select class="select small" id="mtr-iface">
                          <option value="" ${!snap.selectedInterface ? 'selected' : ''}>系统自动选路</option>
                          ${diagIfaces.map(i => `<option value="${WB.esc(i.name)}" ${snap.selectedInterface === i.name ? 'selected' : ''}>${WB.esc(i.displayName)} (${WB.esc(i.iPv4Address || i.ipv4Address)})</option>`).join('')}
                        </select>
                      </div>
                      <label class="row gap8 small" style="cursor:pointer">
                        <input type="checkbox" id="mtr-ptr" ${snap.resolvePtr ? 'checked' : ''}>
                        <span>反查主机名（PTR）</span>
                      </label>
                      <div class="tiny muted">当前引擎：${WB.esc(snap.engineMode)}</div>
                    </div>
                  </div>` : ''}
              </div>

              <div class="popover-anchor">
                <button class="btn lined small" id="mtr-send-btn" ${!(ui.targetDraft || snap.targetInput) ? 'disabled' : ''}>${window.WB_ICONS.svg('send', 13)} 发送到 ▾</button>
                ${ui.openPopover === 'send' ? `
                  <div class="popover-menu right">
                    <button class="menu-item" data-mtr-send="pingTop">批量 Ping</button>
                    <button class="menu-item" data-mtr-send="nmap">端口检测</button>
                    <button class="menu-item" data-mtr-send="joint">综合诊断</button>
                  </div>` : ''}
              </div>

              <div class="popover-anchor">
                <button class="btn lined small" id="mtr-exp-btn" ${!(snap.hops && snap.hops.length) ? 'disabled' : ''}>${window.WB_ICONS.svg('download', 13)} 导出与复核</button>
                ${ui.openPopover === 'export' ? `
                  <div class="popover-menu right xl" id="mtr-exp-pop">
                    <div class="menu-section">导出诊断报告</div>
                    <div class="row gap6" style="padding:4px 6px">
                      <button class="btn lined small grow" data-mtr-export="md">Markdown</button>
                      <button class="btn lined small grow" data-mtr-export="json">JSON</button>
                      <button class="btn lined small grow" data-mtr-export="csv">CSV</button>
                    </div>
                    ${snap.equivalentCommand ? `
                      <div class="menu-sep"></div>
                      <div class="menu-section">等效复核命令</div>
                      <div class="row gap6" style="padding:4px 6px">
                        <code class="mono tiny grow selectable" style="background:var(--paper);padding:6px 8px;border-radius:6px;border:1px solid var(--line);word-break:break-all">${WB.esc(snap.equivalentCommand)}</code>
                        <button class="btn lined tiny" id="mtr-copy-cmd">复制</button>
                      </div>` : ''}
                  </div>` : ''}
              </div>
            </div>
          </div>

          <div class="card row gap10 wrap">
            <input class="input mono grow" id="mtr-target" value="${WB.esc(ui.targetDraft)}" placeholder="输入单个 IPv4 或域名，例如 223.5.5.5 或 github.com" ${snap.running ? 'disabled' : ''}>
            <div class="mode-capsule">
              <button class="${ui.roundMode === '100' ? 'active' : ''}" data-mtr-round="100" ${snap.running ? 'disabled' : ''}>100 轮</button>
              <button class="${ui.roundMode === 'continuous' ? 'active' : ''}" data-mtr-round="continuous" ${snap.running ? 'disabled' : ''}>持续</button>
              <button class="${ui.roundMode === 'custom' ? 'active' : ''}" data-mtr-round="custom" ${snap.running ? 'disabled' : ''}>自定义</button>
            </div>
            ${ui.roundMode === 'custom' ? `<input class="input mono small" id="mtr-custom-r" style="width:74px" value="${WB.esc(ui.customRounds)}" placeholder="1-1000" ${snap.running ? 'disabled' : ''}>` : ''}
            ${snap.running
              ? `<button class="btn danger-fill" id="mtr-stop">${window.WB_ICONS.svg('stop', 13)} 停止</button>`
              : `<button class="btn primary" id="mtr-start">${window.WB_ICONS.svg('play', 13)} 开始追踪</button>`}
            ${snap.hops?.length && !snap.running ? '<button class="btn lined small" id="mtr-clear">清空</button>' : ''}
          </div>

          ${selectedOpt && !selectedOpt.isTunnel && tunnels.length > 0 ? `
            <div class="banner info"><span>提示：已手动绑定物理接口「${WB.esc(selectedOpt.displayName)}」，逐跳探测可能绕过当前活动隧道（${WB.esc(tunnels.map(t => t.name).join(', '))}）。</span></div>` : ''}
          ${selectedOpt && selectedOpt.isTunnel ? `
            <div class="banner warning"><span>提示：已选择隧道接口，代理隧道可能隐藏真实中间跳点；如需核查直连路径请切换物理接口。</span></div>` : ''}
          ${snap.errorMessage ? `<div class="banner error"><span>${WB.esc(snap.errorMessage)}</span></div>` : ''}

          ${showClash ? `
            <div class="card col gap8">
              <div class="space-between wrap">
                <div class="row gap8">
                  <span class="strong">Clash / Mihomo 域名分流核对</span>
                  <span class="tiny muted">对 ${(WB.esc((ui.targetDraft || snap.targetInput).trim()))}:443 发起只读 TLS 握手并核对本地控制接口</span>
                </div>
                <button class="btn lined small" id="mtr-clash-btn" ${snap.clashChecking ? 'disabled' : ''}>
                  ${snap.clashChecking ? '核对中…' : '核对 Clash 分流'}
                </button>
              </div>
              ${snap.clashError ? `<div class="banner warning">${WB.esc(snap.clashError)}</div>` : ''}
              ${snap.clashEvidence ? `
                <div class="col gap6 small" style="padding-top:6px;border-top:1px solid var(--line)">
                  <div class="row gap12 wrap">
                    <span>命中规则：<b class="mono accent">${WB.esc(snap.clashEvidence.rule)}</b>${snap.clashEvidence.rulePayload ? ` <span class="mono muted">(${WB.esc(snap.clashEvidence.rulePayload)})</span>` : ''}</span>
                    <span class="tiny muted mono">源 ${WB.esc(snap.clashEvidence.sourceIP)}:${snap.clashEvidence.sourcePort} · 接口 ${WB.esc(snap.clashEvidence.controlEndpoint)}</span>
                  </div>
                  <div class="row gap6 wrap">
                    <span class="muted">代理链：</span>
                    ${(snap.clashEvidence.chains || []).map((c, idx) => `${idx > 0 ? '<span class="muted">→</span>' : ''}<span class="pill accent-soft">${WB.esc(c)}</span>`).join('')}
                  </div>
                </div>` : ''}
            </div>` : ''}

          ${snap.resolvedIP || snap.effectiveDevice ? `
            <div class="row gap12 small muted wrap">
              ${snap.resolvedIP ? `<span>解析目标：<b class="mono" style="color:var(--ink)">${WB.esc(snap.resolvedIP)}</b></span>` : ''}
              ${snap.selectedInterface
                ? `<span>绑定接口：<b style="color:var(--ink)">${WB.esc(snap.selectedInterface)}</b></span>`
                : snap.estimatedDevice ? `<span>预计出接口：<b style="color:var(--ink)">${WB.esc(snap.estimatedDevice)}</b></span>` : ''}
            </div>` : ''}

          ${snap.diagnosis ? `
            <div class="card col gap6">
              <div class="row gap8">
                ${diagBadge(snap.diagnosis.severity)}
                <span class="strong">${WB.esc(snap.diagnosis.title)}</span>
              </div>
              <div class="small muted">${WB.esc(snap.diagnosis.summary)}</div>
            </div>` : ''}

          <div class="card" style="padding:0;overflow:hidden">
            ${!snap.hops || snap.hops.length === 0 ? `
              <div style="padding:36px;text-align:center" class="muted">输入目标 IPv4 或域名并点击「开始追踪」，将使用免管理员原生引擎逐跳发现并并发采样。</div>
            ` : `
              <div style="overflow-x:auto">
                <table class="diag-table">
                  <thead>
                    <tr>
                      <th style="width:54px">跳数</th>
                      <th>地址与主机名</th>
                      <th class="r">应答丢包</th>
                      <th class="r">发送</th>
                      <th class="r">发现</th>
                      <th class="r">最近</th>
                      <th class="r">平均</th>
                      <th class="r">最小</th>
                      <th class="r">峰值</th>
                      <th class="r">抖动</th>
                      <th style="width:94px">延迟区间</th>
                    </tr>
                  </thead>
                  <tbody>
                    ${snap.hops.map(h => {
                      const isSuspect = snap.diagnosis?.suspectHop === h.hop;
                      const loss = h.lossPercent;
                      const lossCls = loss == null ? 'muted' : loss >= 10 ? 'failure' : loss > 0 ? 'warning' : '';
                      const bestPct = h.bestMs != null ? Math.min(100, (h.bestMs / maxWorst) * 100) : 0;
                      const worstPct = h.worstMs != null ? Math.min(100, (h.worstMs / maxWorst) * 100) : 0;
                      const avgPct = h.avgMs != null ? Math.min(100, (h.avgMs / maxWorst) * 100) : 0;
                      return `
                        <tr class="${isSuspect ? 'suspect-row' : ''}" data-hop-ip="${WB.esc(h.address || '')}">
                          <td class="mono strong">${h.hop}${h.isTarget ? ' <span class="accent" title="目标终点">⚑</span>' : isSuspect ? ' <span class="warning" title="疑似异常跳">▲</span>' : ''}</td>
                          <td>
                            ${h.address ? `
                              <div class="row gap6 wrap">
                                <span class="mono strong">${WB.esc(h.address)}</span>
                                ${h.scopeLabel ? `<span class="pill tiny">${WB.esc(h.scopeLabel)}</span>` : ''}
                                ${h.hostname ? `<span class="tiny muted">${WB.esc(h.hostname)}</span>` : ''}
                              </div>` : '<span class="mono muted">*（无回应）</span>'}
                          </td>
                          <td class="r mono ${lossCls}">${loss != null ? loss.toFixed(1) + '%' : '—'}</td>
                          <td class="r mono muted">${h.sent > 0 ? h.sent : '—'}</td>
                          <td class="r mono muted">${h.discoveryMs != null ? h.discoveryMs.toFixed(1) : '—'}</td>
                          <td class="r mono">${h.lastMs != null ? h.lastMs.toFixed(1) : '—'}</td>
                          <td class="r mono strong">${h.avgMs != null ? h.avgMs.toFixed(1) : '—'}</td>
                          <td class="r mono muted">${h.bestMs != null ? h.bestMs.toFixed(1) : '—'}</td>
                          <td class="r mono muted">${h.worstMs != null ? h.worstMs.toFixed(1) : '—'}</td>
                          <td class="r mono muted">${h.stdDevMs != null ? h.stdDevMs.toFixed(1) : '—'}</td>
                          <td>
                            ${h.avgMs != null ? `
                              <span class="range-bar" title="最小 ${h.bestMs?.toFixed(1)} / 平均 ${h.avgMs?.toFixed(1)} / 最大 ${h.worstMs?.toFixed(1)} ms">
                                <span class="seg" style="left:${bestPct}%;width:${Math.max(4, worstPct - bestPct)}%"></span>
                                <span class="avg-dot" style="left:${avgPct}%"></span>
                              </span>` : '<span class="muted">—</span>'}
                          </td>
                        </tr>`;
                    }).join('')}
                  </tbody>
                </table>
              </div>
            `}
          </div>
        </div>
      </div>
    `;

    bindEvents(snap);
  }

  function bindEvents(snap) {
    const root = document.getElementById('pane-mtr');
    const toggle = (k) => (e) => { e.stopPropagation(); ui.openPopover = ui.openPopover === k ? null : k; render(); };

    root.querySelector('#mtr-opt-btn')?.addEventListener('click', toggle('options'));
    root.querySelector('#mtr-send-btn')?.addEventListener('click', toggle('send'));
    root.querySelector('#mtr-exp-btn')?.addEventListener('click', toggle('export'));
    root.querySelector('#mtr-opt-pop')?.addEventListener('click', e => e.stopPropagation());
    root.querySelector('#mtr-exp-pop')?.addEventListener('click', e => e.stopPropagation());

    root.querySelector('#mtr-iface')?.addEventListener('change', e => WB.rpc('mtr.updateOptions', { selectedInterface: e.target.value || null }));
    root.querySelector('#mtr-ptr')?.addEventListener('change', e => WB.rpc('mtr.updateOptions', { resolvePtr: e.target.checked }));

    root.querySelectorAll('[data-mtr-send]').forEach(b => b.addEventListener('click', () => {
      ui.openPopover = null;
      WB.sendToTab('mtr', b.dataset.mtrSend, (ui.targetDraft || snap.targetInput).trim(), snap.selectedInterface);
    }));

    root.querySelectorAll('[data-mtr-export]').forEach(b => b.addEventListener('click', async () => {
      ui.openPopover = null;
      const r = await WB.rpc('mtr.exportReport', { format: b.dataset.mtrExport });
      if (r.saved) WB.toast('已导出报告：' + r.path);
    }));
    root.querySelector('#mtr-copy-cmd')?.addEventListener('click', () => WB.copyText(snap.equivalentCommand, '复核命令'));

    const inp = root.querySelector('#mtr-target');
    inp?.addEventListener('input', e => { ui.targetDraft = e.target.value; });
    inp?.addEventListener('keydown', e => { if (e.key === 'Enter') startTrace(); });
    root.querySelector('#mtr-custom-r')?.addEventListener('input', e => { ui.customRounds = e.target.value; });

    root.querySelectorAll('[data-mtr-round]').forEach(b => b.addEventListener('click', () => {
      ui.roundMode = b.dataset.mtrRound; render();
    }));

    const startTrace = () => {
      let limit = 100;
      if (ui.roundMode === 'continuous') limit = null;
      else if (ui.roundMode === 'custom') {
        const n = parseInt(ui.customRounds, 10);
        if (isNaN(n) || n < 1 || n > 1000) { WB.toast('自定义轮次请输入 1 至 1000 的整数'); return; }
        limit = n;
      }
      WB.rpc('mtr.start', { target: ui.targetDraft.trim(), roundLimit: limit });
    };

    root.querySelector('#mtr-start')?.addEventListener('click', startTrace);
    root.querySelector('#mtr-stop')?.addEventListener('click', () => WB.rpc('mtr.stop'));
    root.querySelector('#mtr-clear')?.addEventListener('click', () => WB.rpc('mtr.clear'));
    root.querySelector('#mtr-clash-btn')?.addEventListener('click', () => {
      WB.rpc('mtr.checkClash', { domain: (ui.targetDraft || snap.targetInput).trim() });
    });

    // Right-click resolved hop IP
    root.querySelectorAll('tr[data-hop-ip]').forEach(tr => {
      const ip = tr.dataset.hopIp;
      if (!ip) return;
      tr.addEventListener('contextmenu', (e) => {
        e.preventDefault();
        WB.showContextMenu(e.clientX, e.clientY, [
          { label: `复制跳点 IP (${ip})`, onClick: () => WB.copyText(ip, '跳点 IP') },
          { sep: true },
          { label: '发送到：批量 Ping', onClick: () => WB.sendToTab('mtr', 'pingTop', ip, snap.selectedInterface) },
          { label: '发送到：端口检测', onClick: () => WB.sendToTab('mtr', 'nmap', ip, snap.selectedInterface) },
          { label: '发送到：综合诊断', onClick: () => WB.sendToTab('mtr', 'joint', ip, snap.selectedInterface) }
        ]);
      });
    });
  }

  document.addEventListener('click', () => {
    if (ui.openPopover) { ui.openPopover = null; if (WB.state.activeTab === 'mtr') render(); }
  });

  WB.state.renderers.mtrPopulate = (target) => { ui.targetDraft = target || ''; if (WB.state.activeTab === 'mtr') render(); };
  WB.registerTab('mtr', render);
})();
