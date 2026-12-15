(() => {
  const pending = new Map();
  let seq = 0;
  const rpc = (method, params = {}) => new Promise((resolve, reject) => {
    const id = 'q' + (++seq);
    pending.set(id, { resolve, reject });
    window.chrome.webview.postMessage(JSON.stringify({ id, method, params }));
  });
  const fire = (method, params = {}) => {
    window.chrome.webview.postMessage(JSON.stringify({ id: '', method, params }));
  };

  const state = { app: null, net: null, ping: null, mtr: null, nmap: null, joint: null, gearOpen: false };
  let toastTimer = null;
  const showToast = (msg) => {
    const el = document.getElementById('quick-toast');
    el.textContent = msg;
    el.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { el.hidden = true; }, 1800);
  };

  const esc = (s) => String(s ?? '').replace(/[&<>"']/g, m => ({ '&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;' }[m]));

  function applyTheme() {
    if (!state.app) return;
    const dark = state.app.theme === 'dark' || (state.app.theme === 'system' && state.app.effectiveDark);
    document.body.dataset.theme = dark ? 'dark' : 'light';
  }

  function reportHeight() {
    requestAnimationFrame(() => {
      const el = document.getElementById('quick-root');
      if (!el) return;
      const h = Math.ceil(el.scrollHeight + 2);
      fire('quick.resize', { height: h });
    });
  }

  function render() {
    applyTheme();
    const root = document.getElementById('quick-root');
    if (!state.net || !state.ping || !state.app) {
      root.innerHTML = '<div class="quick-loading muted">正在读取本机网络状态…</div>';
      reportHeight();
      return;
    }
    const net = state.net;
    const ping = state.ping;
    const adapters = net.adapters || [];
    const selected = adapters.find(a => a.id === net.selectedAdapterId) || adapters[0] || null;
    const wifiRunning = selected && !selected.isWiFi
      ? adapters.find(a => a.isWiFi && a.current && a.current.address && a.linkActive)
      : null;
    const matchedPreset = net.selectedMatchedPreset;
    const recentIds = selected && net.recentPresets ? (net.recentPresets[selected.id] || []) : [];
    const recentPresets = recentIds.map(id => (net.presets || []).find(p => p.id === id)).filter(Boolean).slice(0, 2);
    const canRestore = selected && net.canRestoreMap && net.canRestoreMap[selected.id];

    const exit = net.defaultExit;
    const exitLabel = !exit ? '—' : exit.kind === 'absent' ? '无 IPv4 默认出口'
      : exit.kind === 'unknown' ? `未知（${exit.reason || '待核对'}）`
      : exit.isTunnel ? `隧道（${exit.interfaceAlias}）`
      : exit.isWiFi ? `无线（${exit.interfaceAlias}）`
      : `有线（${exit.interfaceAlias}）`;

    const tunnels = net.tunnels || [];
    const runningIp = selected && selected.linkActive && selected.current && selected.current.address && selected.current.address !== '0.0.0.0'
      ? selected.current.address : null;
    const pendingStatic = selected && selected.config && selected.config.configMethod === 'Manual' && selected.config.address && selected.config.address !== runningIp
      ? selected.config : null;

    const shortcuts = [
      { code: 0, label: 'Ctrl+Alt+I' },
      { code: 1, label: 'Ctrl+Alt+J' },
      { code: 2, label: 'Ctrl+Alt+K' },
      { code: -1, label: '关闭快捷键' }
    ];

    const runningDiags = [];
    if (state.mtr && state.mtr.running)
      runningDiags.push({ tab: 2, title: '路径追踪运行中', detail: state.mtr.currentRound > 0 ? `第 ${state.mtr.currentRound} 轮 · ${state.mtr.targetInput}` : state.mtr.phase });
    if (state.nmap && state.nmap.running)
      runningDiags.push({ tab: 3, title: '端口检测运行中', detail: state.nmap.targetInput || '检测中' });
    if (state.joint && state.joint.running)
      runningDiags.push({ tab: 4, title: '综合诊断运行中', detail: state.joint.targetInput || '诊断中' });

    root.innerHTML = `
      <div class="quick-header">
        <div class="row gap8">
          <span class="quick-app-icon">${window.WB_ICONS.renderAppIcon(state.app.icon || 'original', 20)}</span>
          <span class="quick-title">网络工作台</span>
        </div>
        <div class="popover-anchor">
          <button class="btn icon-only small" id="q-gear" title="设置">${window.WB_ICONS.svg('settings', 15)}</button>
          ${state.gearOpen ? `
            <div class="popover-menu right quick-gear-menu">
              <div class="menu-section">外观主题</div>
              ${[['system','跟随系统'],['light','暖纸浅色'],['dark','暖纸深色']].map(([k,l]) => `
                <button class="menu-item ${state.app.theme === k ? 'checked' : ''}" data-theme-set="${k}">
                  <span>${l}</span><span class="check-mark">${state.app.theme === k ? '✓' : ''}</span>
                </button>`).join('')}
              <div class="menu-sep"></div>
              <div class="menu-section">应用图标</div>
              <div class="icon-grid-mini">
                ${window.WB_ICONS.APP_ICONS.map(ic => `
                  <button class="icon-pick-btn ${state.app.icon === ic.id ? 'active' : ''}" data-icon-set="${ic.id}" title="${ic.title}">
                    ${window.WB_ICONS.renderAppIcon(ic.id, 22)}
                  </button>`).join('')}
              </div>
              <div class="menu-sep"></div>
              <div class="menu-section">全局快捷键</div>
              ${shortcuts.map(s => `
                <button class="menu-item ${state.app.globalShortcut === s.code ? 'checked' : ''}" data-shortcut-set="${s.code}">
                  <span class="mono">${s.label}</span><span class="check-mark">${state.app.globalShortcut === s.code ? '✓' : ''}</span>
                </button>`).join('')}
              <div class="menu-sep"></div>
              <button class="menu-item danger" id="q-quit">退出网络工作台</button>
            </div>` : ''}
        </div>
      </div>

      <div class="quick-card">
        <div class="q-kv">
          <span class="q-k">默认出口</span>
          <span class="q-v">${esc(exitLabel)}</span>
        </div>
        <div class="q-kv">
          <span class="q-k">IPv4 隧道</span>
          <div class="q-v-stack">
            ${tunnels.length === 0 ? '<span class="muted">暂无</span>' : tunnels.map(t => `
              <button class="copy-chip mono" data-copy="${esc(t.iPv4Address || t.ipv4Address)}" title="点击复制">
                <span>${esc(t.name)}</span><b>${esc(t.iPv4Address || t.ipv4Address)}</b>
              </button>`).join('')}
          </div>
        </div>
        ${wifiRunning ? `
          <div class="q-kv">
            <span class="q-k">无线 IPv4</span>
            <button class="copy-chip mono" data-copy="${esc(wifiRunning.current.address)}" title="点击复制">
              <span>${esc(wifiRunning.customAlias || wifiRunning.name)}</span><b>${esc(wifiRunning.current.address)}</b>
            </button>
          </div>` : ''}
        ${selected ? `
          <div class="q-sep"></div>
          <div class="q-kv">
            <span class="q-k">${selected.isWiFi ? '无线网卡' : '有线网卡'}</span>
            <span class="q-v truncate">${esc(selected.customAlias || selected.name)}</span>
          </div>
          <div class="q-kv">
            <span class="q-k">运行地址</span>
            ${runningIp
              ? `<button class="copy-chip mono" data-copy="${esc(runningIp)}" title="点击复制"><b>${esc(runningIp)}</b></button>`
              : '<span class="muted">暂无 IPv4</span>'}
          </div>
          ${pendingStatic ? `
            <div class="q-kv">
              <span class="q-k">已配置 · 未生效</span>
              <button class="copy-chip mono warn" data-copy="${esc(pendingStatic.address)}" title="点击复制"><b>${esc(pendingStatic.address)}</b></button>
            </div>` : ''}
          ${matchedPreset ? `
            <div class="q-kv">
              <span class="q-k">匹配预设</span>
              <span class="pill accent-soft">${esc(matchedPreset.name)}</span>
            </div>` : ''}
        ` : '<div class="muted small">未检测到物理网卡</div>'}
      </div>

      ${ping.totalCount > 0 ? `
        <div class="quick-card">
          <div class="space-between">
            <span class="strong small">批量 Ping</span>
            <span class="pill ${ping.monitoring && !ping.globallyPaused ? 'healthy-soft' : ''}">
              ${ping.discovering ? '发现主机中' : ping.monitoring ? (ping.globallyPaused ? '已暂停' : '监控中') : '未开始'}
            </span>
          </div>
          <div class="q-ping-counts">
            <button class="q-stat" data-open-tab="1" data-ping-filter="all">
              <span class="muted">总数</span><b class="mono">${ping.totalCount}</b>
            </button>
            <button class="q-stat healthy" data-open-tab="1" data-ping-filter="online">
              <span>连通 ›</span><b class="mono">${ping.onlineCount}</b>
            </button>
            <button class="q-stat ${ping.abnormalCount > 0 ? 'accent' : ''}" data-open-tab="1" data-ping-filter="abnormal">
              <span>异常 ›</span><b class="mono">${ping.abnormalCount}</b>
            </button>
          </div>
          <div class="muted tiny">未测 ${ping.pendingCount}　暂停 ${ping.pausedCount}</div>
        </div>` : ''}

      ${runningDiags.map(d => `
        <button class="quick-diag-row" data-open-tab="${d.tab}">
          <span class="dot pulse"></span>
          <span class="strong small">${esc(d.title)}</span>
          <span class="muted tiny truncate">${esc(d.detail)}</span>
          <span class="muted">›</span>
        </button>`).join('')}

      ${recentPresets.length > 0 ? `
        <div class="quick-section">
          <div class="muted tiny">最近预设</div>
          <div class="q-preset-list">
            ${recentPresets.map(p => `
              <button class="quick-preset-btn" data-apply-preset="${esc(p.id)}">
                <span class="strong small">${esc(p.name)}</span>
                <span class="mono muted tiny">${esc(p.address)}</span>
              </button>`).join('')}
          </div>
        </div>` : ''}

      <div class="quick-module-bar">
        <button class="btn recessed tiny" data-open-tab="1">批量 Ping</button>
        <button class="btn recessed tiny" data-open-tab="2">路径追踪</button>
        <button class="btn recessed tiny" data-open-tab="3">端口检测</button>
        <button class="btn recessed tiny" data-open-tab="4">综合诊断</button>
      </div>

      <button class="btn lined full-width small" id="q-paste-ping">${window.WB_ICONS.svg('clipboard', 14)} 粘贴到批量 Ping</button>

      <div class="quick-footer">
        ${canRestore ? '<button class="btn lined small" id="q-restore">恢复上次配置…</button>' : '<span></span>'}
        <button class="btn primary small" id="q-open-net">${net.unread ? '网络配置 · 有新结果' : '网络配置'}</button>
      </div>
    `;

    bindEvents();
    reportHeight();
  }

  function bindEvents() {
    document.getElementById('q-gear')?.addEventListener('click', (e) => {
      e.stopPropagation();
      state.gearOpen = !state.gearOpen;
      render();
    });
    document.querySelectorAll('[data-theme-set]').forEach(el => el.addEventListener('click', async () => {
      const res = await rpc('app.setTheme', { theme: el.dataset.themeSet });
      state.app.theme = res.theme;
      state.app.effectiveDark = res.effectiveDark;
      state.gearOpen = false;
      render();
    }));
    document.querySelectorAll('[data-icon-set]').forEach(el => el.addEventListener('click', async () => {
      const res = await rpc('app.setIcon', { icon: el.dataset.iconSet });
      state.app.icon = res.icon;
      state.gearOpen = false;
      render();
    }));
    document.querySelectorAll('[data-shortcut-set]').forEach(el => el.addEventListener('click', async () => {
      const res = await rpc('app.setGlobalShortcut', { choice: Number(el.dataset.shortcutSet) });
      state.app.globalShortcut = res.globalShortcut;
      state.gearOpen = false;
      render();
    }));
    document.getElementById('q-quit')?.addEventListener('click', () => rpc('app.quit'));
    document.querySelectorAll('[data-copy]').forEach(el => el.addEventListener('click', async () => {
      await rpc('app.copyText', { text: el.dataset.copy });
      showToast(`已复制 ${el.dataset.copy}`);
    }));
    document.querySelectorAll('[data-open-tab]').forEach(el => el.addEventListener('click', () => {
      rpc('app.openMainWindow', { tabIndex: Number(el.dataset.openTab), pingFilter: el.dataset.pingFilter || null });
    }));
    document.querySelectorAll('[data-apply-preset]').forEach(el => el.addEventListener('click', async () => {
      await rpc('net.preparePreset', { presetId: el.dataset.applyPreset });
      await rpc('app.openMainWindow', { tabIndex: 0 });
    }));
    document.getElementById('q-paste-ping')?.addEventListener('click', async () => {
      await rpc('ping.importClipboard');
      await rpc('app.openMainWindow', { tabIndex: 1 });
    });
    document.getElementById('q-restore')?.addEventListener('click', async () => {
      await rpc('net.prepareRestore', {});
      await rpc('app.openMainWindow', { tabIndex: 0 });
    });
    document.getElementById('q-open-net')?.addEventListener('click', () => rpc('app.openMainWindow', { tabIndex: 0 }));
  }

  document.addEventListener('click', () => {
    if (state.gearOpen) { state.gearOpen = false; render(); }
  });
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') fire('quick.close');
  });

  window.chrome.webview.addEventListener('message', (ev) => {
    const msg = typeof ev.data === 'string' ? JSON.parse(ev.data) : ev.data;
    if (msg.id && pending.has(msg.id)) {
      const p = pending.get(msg.id);
      pending.delete(msg.id);
      if (msg.ok) p.resolve(msg.result); else p.reject(new Error(msg.error || 'RPC error'));
      return;
    }
    if (msg.event === 'net.updated') { state.net = msg.data; render(); }
    if (msg.event === 'ping.updated') { state.ping = msg.data; render(); }
    if (msg.event === 'mtr.updated') { state.mtr = msg.data; render(); }
    if (msg.event === 'nmap.updated') { state.nmap = msg.data; render(); }
    if (msg.event === 'joint.updated') { state.joint = msg.data; render(); }
    if (msg.event === 'app.updated' && state.app) { Object.assign(state.app, msg.data); render(); }
  });

  rpc('app.getInitialState').then(init => {
    state.app = init;
    state.net = init.network;
    state.ping = init.ping;
    state.mtr = init.mtr;
    state.nmap = init.nmap;
    state.joint = init.joint;
    render();
  });
})();
