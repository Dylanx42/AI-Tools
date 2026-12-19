(() => {
  const pending = new Map();
  let seq = 0;

  const TABS = [
    { id: 'network', idx: 0, title: '网络配置', icon: 'network', key: 'Ctrl+1' },
    { id: 'pingTop', idx: 1, title: '批量 Ping', icon: 'pulse', key: 'Ctrl+2' },
    { id: 'mtr', idx: 2, title: '路径追踪', icon: 'mtr', key: 'Ctrl+3' },
    { id: 'nmap', idx: 3, title: '端口检测', icon: 'nmap', key: 'Ctrl+4' },
    { id: 'joint', idx: 4, title: '综合诊断', icon: 'joint', key: 'Ctrl+5' }
  ];

  const state = {
    app: null,
    net: null,
    ping: null,
    mtr: null,
    nmap: null,
    joint: null,
    activeTab: 'pingTop',
    renderers: {}
  };

  function rpc(method, params = {}) {
    return new Promise((resolve, reject) => {
      const id = 'm' + (++seq);
      pending.set(id, { resolve, reject });
      window.chrome.webview.postMessage(JSON.stringify({ id, method, params }));
    });
  }

  function esc(s) {
    return String(s ?? '').replace(/[&<>"']/g, m => ({
      '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
    }[m]));
  }

  let toastTimer = null;
  function toast(msg) {
    const el = document.getElementById('toast');
    el.textContent = msg;
    el.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { el.hidden = true; }, 2400);
  }

  let noticeTimer = null;
  function showGlobalNotice(msg, ms = 5000) {
    const bar = document.getElementById('global-notice');
    document.getElementById('global-notice-text').textContent = msg;
    bar.hidden = false;
    clearTimeout(noticeTimer);
    if (ms > 0) noticeTimer = setTimeout(() => { bar.hidden = true; }, ms);
  }

  function hideGlobalNotice() {
    document.getElementById('global-notice').hidden = true;
  }

  function applyTheme() {
    if (!state.app) return;
    const dark = state.app.theme === 'dark' || (state.app.theme === 'system' && state.app.effectiveDark);
    document.body.dataset.theme = dark ? 'dark' : 'light';
  }

  function renderTabs() {
    const nav = document.getElementById('wb-tabs');
    nav.innerHTML = TABS.map(t => `
      <button class="wb-tab-btn ${state.activeTab === t.id ? 'active' : ''}" data-tab="${t.id}" title="${t.title} (${t.key})">
        ${window.WB_ICONS.svg(t.icon, 15)}
        <span>${t.title}</span>
      </button>
    `).join('');

    nav.querySelectorAll('.wb-tab-btn').forEach(btn => {
      btn.addEventListener('click', () => switchTab(btn.dataset.tab));
    });
  }

  function renderAppearanceMenu() {
    const menu = document.getElementById('menu-appearance');
    if (!state.app) return;
    const shortcuts = [
      { code: 0, label: 'Ctrl+Alt+I' },
      { code: 1, label: 'Ctrl+Alt+J' },
      { code: 2, label: 'Ctrl+Alt+K' },
      { code: -1, label: '关闭全局快捷键' }
    ];
    menu.innerHTML = `
      <div class="menu-section">外观主题</div>
      ${[['system', '跟随系统'], ['light', '暖纸浅色'], ['dark', '暖纸深色']].map(([k, label]) => `
        <button class="menu-item" data-set-theme="${k}">
          <span>${label}</span>
          <span class="check-mark">${state.app.theme === k ? '✓' : ''}</span>
        </button>`).join('')}
      <div class="menu-sep"></div>
      <div class="menu-section">应用图标</div>
      <div class="icon-grid">
        ${window.WB_ICONS.APP_ICONS.map(ic => `
          <button class="icon-pick-btn ${state.app.icon === ic.id ? 'active' : ''}" data-set-icon="${ic.id}">
            ${window.WB_ICONS.renderAppIcon(ic.id, 24)}
            <span>${ic.title}</span>
          </button>`).join('')}
      </div>
      <div class="menu-sep"></div>
      <div class="menu-section">托盘速览全局快捷键</div>
      ${shortcuts.map(s => `
        <button class="menu-item" data-set-shortcut="${s.code}">
          <span class="mono">${s.label}</span>
          <span class="check-mark">${state.app.globalShortcut === s.code ? '✓' : ''}</span>
        </button>`).join('')}
      <div class="menu-sep"></div>
      <button class="menu-item danger" id="menu-quit-app">退出网络工作台 (Ctrl+Q)</button>
    `;

    menu.querySelectorAll('[data-set-theme]').forEach(el => el.addEventListener('click', async () => {
      const res = await rpc('app.setTheme', { theme: el.dataset.setTheme });
      state.app.theme = res.theme;
      state.app.effectiveDark = res.effectiveDark;
      applyTheme();
      renderAppearanceMenu();
      renderActiveTab();
      menu.hidden = true;
    }));

    menu.querySelectorAll('[data-set-icon]').forEach(el => el.addEventListener('click', async () => {
      const res = await rpc('app.setIcon', { icon: el.dataset.setIcon });
      state.app.icon = res.icon;
      renderAppearanceMenu();
      menu.hidden = true;
      toast('已切换应用与托盘图标');
    }));

    menu.querySelectorAll('[data-set-shortcut]').forEach(el => el.addEventListener('click', async () => {
      const res = await rpc('app.setGlobalShortcut', { choice: Number(el.dataset.setShortcut) });
      state.app.globalShortcut = res.globalShortcut;
      renderAppearanceMenu();
      menu.hidden = true;
      toast('已更新全局快捷键');
    }));

    menu.querySelector('#menu-quit-app')?.addEventListener('click', () => rpc('app.quit'));
  }

  function switchTab(tabId, opts = {}) {
    state.activeTab = tabId;
    renderTabs();
    TABS.forEach(t => {
      const pane = document.getElementById('pane-' + t.id);
      if (pane) pane.hidden = t.id !== tabId;
    });
    if (tabId === 'network' && state.net?.unread) {
      rpc('net.markRead').catch(() => {});
    }
    if (tabId === 'pingTop' && opts.pingFilter && state.renderers.pingTopSetFilter) {
      state.renderers.pingTopSetFilter(opts.pingFilter);
    }
    renderActiveTab();
  }

  function renderActiveTab() {
    const fn = state.renderers[state.activeTab];
    if (fn) fn();
  }

  async function copyText(text, label) {
    if (!text) return;
    await rpc('app.copyText', { text });
    toast(label ? `已复制${label}` : '已复制到剪贴板');
  }

  async function sendToTab(fromTab, toTab, target, interfaceName = null) {
    try {
      const res = await rpc('transfer.send', { fromTab, toTab, target, interfaceName });
      if (!res.accepted) {
        showGlobalNotice(res.message || '无法发送到目标页签', 6000);
        return false;
      }
      showGlobalNotice(res.message, 3200);
      return true;
    } catch (e) {
      showGlobalNotice(e.message, 5000);
      return false;
    }
  }

  // Modal helpers
  function closeModal() {
    document.getElementById('modal-root').innerHTML = '';
  }

  function openModal({ title, bodyHtml, footerHtml = '', narrow = false, onMount = null }) {
    const root = document.getElementById('modal-root');
    root.innerHTML = `
      <div class="modal-backdrop" id="modal-backdrop">
        <div class="modal-sheet ${narrow ? 'narrow' : ''}" role="dialog" aria-modal="true">
          <div class="modal-header">
            <h3>${esc(title)}</h3>
            <button class="btn icon-only tiny" id="modal-x" title="关闭 (Esc)">✕</button>
          </div>
          <div class="modal-body" id="modal-body">${bodyHtml}</div>
          ${footerHtml ? `<div class="modal-footer" id="modal-footer">${footerHtml}</div>` : ''}
        </div>
      </div>
    `;
    root.querySelector('#modal-x')?.addEventListener('click', closeModal);
    root.querySelector('#modal-backdrop')?.addEventListener('click', (e) => {
      if (e.target.id === 'modal-backdrop') closeModal();
    });
    if (onMount) onMount(root);
  }

  function confirmModal({ title, message, confirmLabel = '确认', cancelLabel = '取消', danger = false, defaultCancel = false }) {
    return new Promise((resolve) => {
      openModal({
        title,
        narrow: true,
        bodyHtml: `<div style="white-space:pre-line;line-height:1.6">${esc(message)}</div>`,
        footerHtml: `
          <button class="btn ${defaultCancel ? 'primary' : 'lined'}" id="cfm-cancel">${esc(cancelLabel)}</button>
          <button class="btn ${danger ? 'danger-fill' : (defaultCancel ? 'lined' : 'primary')}" id="cfm-ok">${esc(confirmLabel)}</button>
        `,
        onMount: (root) => {
          const finish = (val) => { closeModal(); resolve(val); };
          root.querySelector('#cfm-cancel').addEventListener('click', () => finish(false));
          root.querySelector('#cfm-ok').addEventListener('click', () => finish(true));
          root.querySelector('#modal-x').addEventListener('click', () => resolve(false));
          if (defaultCancel) root.querySelector('#cfm-cancel').focus();
        }
      });
    });
  }

  function promptModal({ title, label, value = '', placeholder = '', confirmLabel = '保存', hint = '' }) {
    return new Promise((resolve) => {
      openModal({
        title,
        narrow: true,
        bodyHtml: `
          <div class="field-group">
            <label>${esc(label)}</label>
            <input class="input" id="prm-input" value="${esc(value)}" placeholder="${esc(placeholder)}">
            ${hint ? `<div class="muted small">${esc(hint)}</div>` : ''}
          </div>
        `,
        footerHtml: `
          <button class="btn lined" id="prm-cancel">取消</button>
          <button class="btn primary" id="prm-ok">${esc(confirmLabel)}</button>
        `,
        onMount: (root) => {
          const input = root.querySelector('#prm-input');
          input.focus();
          input.select();
          const submit = () => { const v = input.value; closeModal(); resolve(v); };
          root.querySelector('#prm-ok').addEventListener('click', submit);
          root.querySelector('#prm-cancel').addEventListener('click', () => { closeModal(); resolve(null); });
          input.addEventListener('keydown', (e) => { if (e.key === 'Enter') submit(); });
        }
      });
    });
  }

  // Context Menu helper
  function hideContextMenu() {
    document.getElementById('ctx-menu').hidden = true;
  }

  function showContextMenu(x, y, items) {
    const el = document.getElementById('ctx-menu');
    el.innerHTML = items.map((it, i) => {
      if (it.sep) return '<div class="menu-sep"></div>';
      return `<button class="menu-item ${it.danger ? 'danger' : ''}" data-ctx="${i}" ${it.disabled ? 'disabled' : ''}>
        <span>${esc(it.label)}</span>
        ${it.hint ? `<span class="muted tiny">${esc(it.hint)}</span>` : ''}
      </button>`;
    }).join('');
    el.hidden = false;
    const rect = el.getBoundingClientRect();
    const left = Math.min(x, window.innerWidth - rect.width - 8);
    const top = Math.min(y, window.innerHeight - rect.height - 8);
    el.style.left = Math.max(8, left) + 'px';
    el.style.top = Math.max(8, top) + 'px';

    el.querySelectorAll('[data-ctx]').forEach(btn => {
      btn.addEventListener('click', () => {
        const idx = Number(btn.dataset.ctx);
        hideContextMenu();
        items[idx]?.onClick?.();
      });
    });
  }

  function formatTime(iso) {
    if (!iso) return '—';
    const d = new Date(iso);
    if (isNaN(d.getTime())) return String(iso);
    const pad = n => String(n).padStart(2, '0');
    return `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
  }

  function formatDateTime(iso) {
    if (!iso) return '—';
    const d = new Date(iso);
    if (isNaN(d.getTime())) return String(iso);
    const pad = n => String(n).padStart(2, '0');
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
  }

  function isEditableFocused() {
    const el = document.activeElement;
    if (!el) return false;
    const tag = el.tagName;
    return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || el.isContentEditable;
  }

  // Global bindings
  document.getElementById('btn-appearance').addEventListener('click', (e) => {
    e.stopPropagation();
    const m = document.getElementById('menu-appearance');
    m.hidden = !m.hidden;
    if (!m.hidden) renderAppearanceMenu();
  });
  document.getElementById('btn-quick-open').addEventListener('click', () => rpc('app.toggleQuickEntry'));
  document.getElementById('global-notice-close').addEventListener('click', hideGlobalNotice);

  document.addEventListener('click', () => {
    document.getElementById('menu-appearance').hidden = true;
    hideContextMenu();
  });

  document.addEventListener('keydown', async (e) => {
    if (e.key === 'Escape') {
      closeModal();
      hideContextMenu();
      document.getElementById('menu-appearance').hidden = true;
      return;
    }
    // Ctrl+V direct Excel paste on PingTop when no text input has focus
    if ((e.ctrlKey || e.metaKey) && !e.shiftKey && !e.altKey && e.key.toLowerCase() === 'v') {
      if (state.activeTab === 'pingTop' && !isEditableFocused() && !document.getElementById('modal-root').innerHTML) {
        e.preventDefault();
        if (e.repeat) return;
        const res = await rpc('ping.importClipboard');
        if (res.message) toast(res.message);
        else if (res.added > 0) toast(`已粘贴导入 ${res.added} 个目标`);
        else toast('剪贴板中没有新的有效目标');
      }
    }
  });

  // WebView2 message listener
  window.chrome.webview.addEventListener('message', (ev) => {
    const msg = typeof ev.data === 'string' ? JSON.parse(ev.data) : ev.data;
    if (msg.id && pending.has(msg.id)) {
      const p = pending.get(msg.id);
      pending.delete(msg.id);
      if (msg.ok) p.resolve(msg.result);
      else p.reject(new Error(msg.error || '请求失败'));
      return;
    }
    if (msg.event === 'app.updated' && state.app) {
      Object.assign(state.app, msg.data);
      applyTheme();
      renderAppearanceMenu();
      renderActiveTab();
    } else if (msg.event === 'app.navigate') {
      switchTab(msg.data.tab, { pingFilter: msg.data.pingFilter });
    } else if (msg.event === 'net.updated') {
      state.net = msg.data;
      if (state.activeTab === 'network') renderActiveTab();
    } else if (msg.event === 'ping.updated') {
      state.ping = msg.data;
      if (state.activeTab === 'pingTop') renderActiveTab();
    } else if (msg.event === 'mtr.updated') {
      state.mtr = msg.data;
      if (state.activeTab === 'mtr') renderActiveTab();
    } else if (msg.event === 'nmap.updated') {
      state.nmap = msg.data;
      if (state.activeTab === 'nmap') renderActiveTab();
    } else if (msg.event === 'joint.updated') {
      state.joint = msg.data;
      if (state.activeTab === 'joint') renderActiveTab();
    } else if (msg.event === 'transfer.populate') {
      if (msg.data.tab === 'mtr' && state.renderers.mtrPopulate) {
        state.renderers.mtrPopulate(msg.data.target);
      }
    }
  });

  window.WB = {
    state, rpc, esc, toast, showGlobalNotice, hideGlobalNotice,
    switchTab, copyText, sendToTab, openModal, closeModal, confirmModal,
    promptModal, showContextMenu, hideContextMenu, formatTime, formatDateTime,
    registerTab(id, renderFn) { state.renderers[id] = renderFn; }
  };

  window.addEventListener('DOMContentLoaded', async () => {
    try {
      const init = await rpc('app.getInitialState');
      state.app = init;
      state.net = init.network;
      state.ping = init.ping;
      state.mtr = init.mtr;
      state.nmap = init.nmap;
      state.joint = init.joint;
      applyTheme();
      renderAppearanceMenu();
      switchTab(init.activeTab || 'pingTop', { pingFilter: init.initialPingFilter });
    } catch (e) {
      showGlobalNotice('初始化失败：' + e.message, 0);
    }
  });
})();
