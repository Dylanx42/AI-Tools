(() => {
  const ui = {
    portFilter: 'all', // all | open | closed | unconfirmed
    openPopover: null // options | send | export
  };

  const PRESETS = [
    { id: 'opsCommon', label: '运维常用 (22,443,10050)' },
    { id: 'networkDevice', label: '网络设备 (22,23,80,443,161,179,830)' },
    { id: 'webCommon', label: 'Web 常用 (80,443,8080,8443)' },
    { id: 'hostDiscoveryOnly', label: '仅主机发现 (-sn)' },
    { id: 'custom', label: '自定义端口' }
  ];

  function portBadge(state) {
    if (state === 'open') return '<span class="pill healthy-soft">开放</span>';
    if (state === 'closed') return '<span class="pill failure-soft">关闭</span>';
    return '<span class="pill warning-soft">未确认/过滤</span>';
  }

  function matchPortFilter(p) {
    if (ui.portFilter === 'open') return p.state === 'open';
    if (ui.portFilter === 'closed') return p.state === 'closed';
    if (ui.portFilter === 'unconfirmed') return p.state !== 'open' && p.state !== 'closed';
    return true;
  }

  function render() {
    const root = document.getElementById('pane-nmap');
    const snap = WB.state.nmap;
    if (!snap) return;

    const diagIfaces = WB.state.net?.diagnosticInterfaces || [];
    const discoveryOnly = snap.presetId === 'hostDiscoveryOnly';
    const sendTarget = snap.hosts?.[0]?.address || snap.targetInput || '';
    const sendIface = snap.hosts?.length ? snap.resultInterface : snap.selectedInterface;

    const allPorts = (snap.hosts || []).flatMap(h => h.ports || []);
    const cOpen = allPorts.filter(p => p.state === 'open').length;
    const cClosed = allPorts.filter(p => p.state === 'closed').length;
    const cUnconf = allPorts.length - cOpen - cClosed;

    root.innerHTML = `
      <div class="diag-scroll">
        <div class="diag-page">
          <div class="space-between wrap">
            <div class="row gap8">
              <h1 class="page-title">端口检测</h1>
              <span class="pill ${snap.running ? 'healthy-soft' : snap.pendingConfirmation ? 'warning-soft' : ''}">
                ${snap.running ? '检测中…' : snap.pendingConfirmation ? '待确认' : '就绪'}
              </span>
              <span class="tiny muted">${WB.esc(snap.engineLabel)}</span>
            </div>
            <div class="row gap6">
              <div class="popover-anchor">
                <button class="btn lined small" id="nm-opt-btn">${window.WB_ICONS.svg('settings', 13)} 参数</button>
                ${ui.openPopover === 'options' ? `
                  <div class="popover-menu right wide" id="nm-opt-pop">
                    <div class="menu-section">检测参数</div>
                    <div class="col gap10" style="padding:4px 6px">
                      <div class="field-group">
                        <label>出接口</label>
                        <select class="select small" id="nm-iface">
                          <option value="" ${!snap.selectedInterface ? 'selected' : ''}>系统自动选路</option>
                          ${diagIfaces.map(i => `<option value="${WB.esc(i.name)}" ${snap.selectedInterface === i.name ? 'selected' : ''}>${WB.esc(i.displayName)} (${WB.esc(i.iPv4Address || i.ipv4Address)})</option>`).join('')}
                        </select>
                      </div>
                      <label class="row gap8 small" style="cursor:${snap.hasNmapBinary && !discoveryOnly ? 'pointer' : 'not-allowed'};opacity:${snap.hasNmapBinary && !discoveryOnly ? 1 : 0.5}">
                        <input type="checkbox" id="nm-sv" ${snap.serviceVersion ? 'checked' : ''} ${(!snap.hasNmapBinary || discoveryOnly) ? 'disabled' : ''}>
                        <span>识别服务版本（-sV）</span>
                      </label>
                      ${!snap.hasNmapBinary ? '<div class="tiny muted">本机未安装 Nmap，当前使用内置 TCP Connect / ICMP 兜底，不支持 -sV 协议指纹探测。</div>' : ''}
                    </div>
                  </div>` : ''}
              </div>

              <div class="popover-anchor">
                <button class="btn lined small" id="nm-send-btn" ${!sendTarget ? 'disabled' : ''}>${window.WB_ICONS.svg('send', 13)} 发送到 ▾</button>
                ${ui.openPopover === 'send' ? `
                  <div class="popover-menu right">
                    <button class="menu-item" data-nm-send="pingTop">批量 Ping</button>
                    <button class="menu-item" data-nm-send="mtr">路径追踪</button>
                    <button class="menu-item" data-nm-send="joint">综合诊断</button>
                  </div>` : ''}
              </div>

              <div class="popover-anchor">
                <button class="btn lined small" id="nm-exp-btn" ${!(snap.hosts && snap.hosts.length) ? 'disabled' : ''}>${window.WB_ICONS.svg('download', 13)} 导出与复核</button>
                ${ui.openPopover === 'export' ? `
                  <div class="popover-menu right xl" id="nm-exp-pop">
                    <div class="menu-section">导出完整结果（不受状态筛选过滤）</div>
                    <div class="row gap6" style="padding:4px 6px">
                      <button class="btn lined small grow" data-nm-export="md">Markdown</button>
                      <button class="btn lined small grow" data-nm-export="json">JSON</button>
                      <button class="btn lined small grow" data-nm-export="csv">CSV</button>
                    </div>
                    ${snap.equivalentCommand ? `
                      <div class="menu-sep"></div>
                      <div class="menu-section">等效复核命令</div>
                      <div class="row gap6" style="padding:4px 6px">
                        <code class="mono tiny grow selectable" style="background:var(--paper);padding:6px 8px;border-radius:6px;border:1px solid var(--line);word-break:break-all">${WB.esc(snap.equivalentCommand)}</code>
                        <button class="btn lined tiny" id="nm-copy-cmd">复制</button>
                      </div>` : ''}
                  </div>` : ''}
              </div>
            </div>
          </div>

          <div class="card col gap10">
            <div class="row gap8 wrap">
              <input class="input mono grow" id="nm-target" value="${WB.esc(snap.targetInput)}" placeholder="输入 IPv4、域名或 CIDR（最大 /22），多目标用逗号或空格分隔" ${snap.running ? 'disabled' : ''}>
              <select class="select" id="nm-preset" ${snap.running ? 'disabled' : ''}>
                ${PRESETS.map(p => `<option value="${p.id}" ${snap.presetId === p.id ? 'selected' : ''}>${WB.esc(p.label)}</option>`).join('')}
              </select>
              ${!discoveryOnly ? `<input class="input mono" id="nm-ports" style="width:200px" value="${WB.esc(snap.portSpec)}" placeholder="如 22,80,443,8000-8010" ${snap.running ? 'disabled' : ''}>` : ''}
              ${snap.running
                ? `<button class="btn danger-fill" id="nm-stop">${window.WB_ICONS.svg('stop', 13)} 停止</button>`
                : `<button class="btn primary" id="nm-start">${window.WB_ICONS.svg('play', 13)} 开始检测</button>`}
              ${snap.hosts?.length && !snap.running ? '<button class="btn lined small" id="nm-clear">清空</button>' : ''}
            </div>
          </div>

          ${snap.errorMessage ? `<div class="banner error"><span>${WB.esc(snap.errorMessage)}</span></div>` : ''}

          ${snap.pendingConfirmation ? `
            <div class="banner warning">
              <div class="col gap4">
                <span class="strong">需要二次确认（共 ${snap.pendingConfirmation.targetCount} 台 × ${snap.pendingConfirmation.portCount} 端口 = ${snap.pendingConfirmation.totalProbes} 次探测）</span>
                ${(snap.pendingConfirmation.warnings || []).map(w => `<span class="small">• ${WB.esc(w)}</span>`).join('')}
              </div>
              <div class="row gap6">
                <button class="btn lined small" id="nm-cfm-cancel">取消</button>
                <button class="btn primary small" id="nm-cfm-go">确认继续扫描</button>
              </div>
            </div>` : ''}

          ${snap.hosts && snap.hosts.length > 0 ? `
            <div class="card space-between wrap">
              <div class="row gap8 wrap">
                <span class="strong">${WB.esc(snap.summary || '')}</span>
                ${snap.elapsedSeconds != null ? `<span class="mono tiny muted">耗时 ${snap.elapsedSeconds.toFixed(2)}s</span>` : ''}
              </div>
              ${allPorts.length > 0 ? `
                <div class="filter-pills">
                  ${[
                    ['all', '全部', allPorts.length],
                    ['open', '开放', cOpen],
                    ['closed', '关闭', cClosed],
                    ['unconfirmed', '未确认', cUnconf]
                  ].map(([k, l, c]) => `<button class="filter-pill ${ui.portFilter === k ? 'active' : ''}" data-nm-pf="${k}">${l} <span class="cnt mono">${c}</span></button>`).join('')}
                </div>` : ''}
            </div>

            ${snap.hosts.map(h => {
              const visPorts = (h.ports || []).filter(matchPortFilter);
              return `
                <div class="card col gap10">
                  <div class="space-between wrap">
                    <div class="row gap8">
                      <span class="mono strong" style="font-size:15px">${WB.esc(h.address)}</span>
                      ${h.hostname ? `<span class="small muted">${WB.esc(h.hostname)}</span>` : ''}
                      <span class="pill ${h.status === '在线' ? 'healthy-soft' : 'warning-soft'}">${WB.esc(h.status)}</span>
                      ${h.statusReason ? `<span class="tiny mono muted">${WB.esc(h.statusReason)}</span>` : ''}
                    </div>
                    <div class="row gap6">
                      <button class="btn lined tiny" data-nm-host-send="mtr" data-host="${WB.esc(h.address)}">路径追踪</button>
                      <button class="btn lined tiny" data-nm-host-send="joint" data-host="${WB.esc(h.address)}">综合诊断</button>
                    </div>
                  </div>
                  ${h.ports && h.ports.length > 0 ? (visPorts.length > 0 ? `
                    <table class="diag-table">
                      <thead><tr><th style="width:19%">端口</th><th style="width:18%">状态</th><th style="width:39%">服务 / 版本</th><th style="width:24%">判定依据</th></tr></thead>
                      <tbody>
                        ${visPorts.map(p => `
                          <tr>
                            <td class="mono strong">${p.port}/${WB.esc(p.protocol)}</td>
                            <td>${portBadge(p.state)}</td>
                            <td class="mono small">${WB.esc(p.service || '—')}${p.version ? ` <span class="muted">${WB.esc(p.version)}</span>` : ''}</td>
                            <td class="mono tiny muted">${WB.esc(p.reason || '—')}</td>
                          </tr>`).join('')}
                      </tbody>
                    </table>` : '<div class="muted small">当前筛选条件下无匹配端口。</div>') : ''}
                </div>`;
            }).join('')}
          ` : `<div class="card muted" style="text-align:center;padding:34px">选择端口模板或输入自定义端口后点「开始检测」。未安装 Nmap 时自动使用内置异步 TCP Connect / ICMP 兜底。</div>`}
        </div>
      </div>
    `;

    bindEvents(snap, sendTarget, sendIface);
  }

  function bindEvents(snap, sendTarget, sendIface) {
    const root = document.getElementById('pane-nmap');
    const toggle = (k) => (e) => { e.stopPropagation(); ui.openPopover = ui.openPopover === k ? null : k; render(); };

    root.querySelector('#nm-opt-btn')?.addEventListener('click', toggle('options'));
    root.querySelector('#nm-send-btn')?.addEventListener('click', toggle('send'));
    root.querySelector('#nm-exp-btn')?.addEventListener('click', toggle('export'));
    root.querySelector('#nm-opt-pop')?.addEventListener('click', e => e.stopPropagation());
    root.querySelector('#nm-exp-pop')?.addEventListener('click', e => e.stopPropagation());

    root.querySelector('#nm-iface')?.addEventListener('change', e => WB.rpc('nmap.updateInputs', { selectedInterface: e.target.value || null }));
    root.querySelector('#nm-sv')?.addEventListener('change', e => WB.rpc('nmap.updateInputs', { serviceVersion: e.target.checked }));

    root.querySelectorAll('[data-nm-send]').forEach(b => b.addEventListener('click', () => {
      ui.openPopover = null;
      WB.sendToTab('nmap', b.dataset.nmSend, sendTarget, sendIface);
    }));
    root.querySelectorAll('[data-nm-host-send]').forEach(b => b.addEventListener('click', () => {
      WB.sendToTab('nmap', b.dataset.nmHostSend, b.dataset.host, sendIface);
    }));
    root.querySelectorAll('[data-nm-export]').forEach(b => b.addEventListener('click', async () => {
      ui.openPopover = null;
      const r = await WB.rpc('nmap.exportReport', { format: b.dataset.nmExport });
      if (r.saved) WB.toast('已导出报告：' + r.path);
    }));
    root.querySelector('#nm-copy-cmd')?.addEventListener('click', () => WB.copyText(snap.equivalentCommand, '复核命令'));

    const targetInp = root.querySelector('#nm-target');
    targetInp?.addEventListener('change', e => WB.rpc('nmap.updateInputs', { targetInput: e.target.value }));
    targetInp?.addEventListener('keydown', async e => {
      if (e.key === 'Enter') {
        await WB.rpc('nmap.updateInputs', { targetInput: targetInp.value });
        WB.rpc('nmap.start');
      }
    });

    root.querySelector('#nm-preset')?.addEventListener('change', e => WB.rpc('nmap.updateInputs', { presetId: e.target.value }));
    const portsInp = root.querySelector('#nm-ports');
    portsInp?.addEventListener('change', e => WB.rpc('nmap.updateInputs', { presetId: 'custom', portSpec: e.target.value }));

    root.querySelector('#nm-start')?.addEventListener('click', async () => {
      const tVal = root.querySelector('#nm-target')?.value ?? snap.targetInput;
      const pVal = root.querySelector('#nm-ports')?.value ?? snap.portSpec;
      await WB.rpc('nmap.updateInputs', { targetInput: tVal, portSpec: pVal });
      await WB.rpc('nmap.start');
    });
    root.querySelector('#nm-stop')?.addEventListener('click', () => WB.rpc('nmap.stop'));
    root.querySelector('#nm-clear')?.addEventListener('click', () => WB.rpc('nmap.clear'));
    root.querySelector('#nm-cfm-cancel')?.addEventListener('click', () => WB.rpc('nmap.updateInputs', { targetInput: snap.targetInput }));
    root.querySelector('#nm-cfm-go')?.addEventListener('click', () => WB.rpc('nmap.start', { confirmedSignature: snap.pendingConfirmation?.confirmationSignature }));

    root.querySelectorAll('[data-nm-pf]').forEach(b => b.addEventListener('click', () => {
      ui.portFilter = b.dataset.nmPf; render();
    }));
  }

  document.addEventListener('click', () => {
    if (ui.openPopover) { ui.openPopover = null; if (WB.state.activeTab === 'nmap') render(); }
  });

  WB.registerTab('nmap', render);
})();
