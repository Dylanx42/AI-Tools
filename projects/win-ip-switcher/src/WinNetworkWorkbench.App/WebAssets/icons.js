(() => {
  const APP_ICONS = [
    { id: 'original', title: '预设交接', bg: null },
    { id: 'pulse', title: '脉冲', bg: '#C56140' },
    { id: 'network', title: '网络节点', bg: '#325BCF' },
    { id: 'radio', title: '波束', bg: '#127B70' },
    { id: 'compass', title: '路由罗盘', bg: '#744CC0' },
    { id: 'lightning', title: '闪电', bg: '#D47415' }
  ];

  const GLYPHS = {
    network: '<rect x="9" y="2" width="6" height="6" rx="1"/><rect x="2" y="16" width="6" height="6" rx="1"/><rect x="16" y="16" width="6" height="6" rx="1"/><path d="M5 16v-4h14v4M12 8v4"/>',
    pulse: '<path d="M2 12h4l3-9.5 6 19 3-9.5h4"/>',
    radio: '<circle cx="12" cy="12" r="2"/><path d="M16.24 7.76a6 6 0 0 1 0 8.48M7.76 16.24a6 6 0 0 1 0-8.48M19.07 4.93a10 10 0 0 1 0 14.14M4.93 19.07a10 10 0 0 1 0-14.14"/>',
    compass: '<circle cx="12" cy="12" r="10"/><polygon points="16.2 7.8 14.1 14.1 7.8 16.2 9.9 9.9 16.2 7.8"/>',
    lightning: '<polygon points="13.5 2.5 3.5 14 11.5 14 10.5 21.5 20.5 10 12.5 10 13.5 2.5"/>',
    mtr: '<circle cx="5" cy="6" r="2.5"/><circle cx="12" cy="12" r="2.5"/><circle cx="19" cy="18" r="2.5"/><path d="M7 7.5l3 3M14 13.5l3 3"/>',
    nmap: '<rect x="3" y="4" width="18" height="12" rx="2"/><path d="M7 20h10M12 16v4M8 10h.01M12 10h.01M16 10h.01"/>',
    joint: '<rect x="5" y="3" width="14" height="18" rx="2"/><path d="M9 8h6M9 12h6M9 16h4"/>',
    settings: '<circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09a1.65 1.65 0 0 0-1-1.51 1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09a1.65 1.65 0 0 0 1.51-1 1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33h.01a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82v.01a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/>',
    clipboard: '<rect x="8" y="2" width="8" height="4" rx="1"/><path d="M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2"/>',
    plus: '<path d="M12 5v14M5 12h14"/>',
    play: '<polygon points="6 4 20 12 6 20 6 4"/>',
    pause: '<rect x="6" y="4" width="4" height="16" rx="1"/><rect x="14" y="4" width="4" height="16" rx="1"/>',
    stop: '<rect x="5" y="5" width="14" height="14" rx="2"/>',
    refresh: '<path d="M21 12a9 9 0 1 1-2.64-6.36"/><path d="M21 3v6h-6"/>',
    trash: '<path d="M3 6h18M8 6V4h8v2M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6"/>',
    sidebar: '<rect x="3" y="4" width="18" height="16" rx="2"/><path d="M9 4v16"/>',
    chart: '<path d="M3 3v18h18"/><path d="M7 14l4-4 4 3 5-6"/>',
    download: '<path d="M12 3v12M7 10l5 5 5-5M4 20h16"/>',
    send: '<path d="M22 2L11 13M22 2l-7 20-4-9-9-4 20-7z"/>',
    copy: '<rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/>',
    flag: '<path d="M5 3v18M5 4h11l-2 4 2 4H5"/>',
    search: '<circle cx="11" cy="11" r="7"/><path d="M20 20l-3.5-3.5"/>',
    radar: '<circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="5"/><path d="M12 12l5-5"/>'
  };

  function svg(name, size = 16) {
    const p = GLYPHS[name] || GLYPHS.network;
    return `<svg width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.85" stroke-linecap="round" stroke-linejoin="round" style="flex:none">${p}</svg>`;
  }

  function renderAppIcon(id, size = 24) {
    if (id === 'original') {
      return `<img src="original-icon.png" width="${size}" height="${size}" alt="预设交接" style="border-radius:${Math.round(size * 0.24)}px;display:block">`;
    }
    const meta = APP_ICONS.find(x => x.id === id) || APP_ICONS[1];
    const glyph = GLYPHS[id] || GLYPHS.pulse;
    return `<svg width="${size}" height="${size}" viewBox="0 0 64 64" style="display:block;flex:none">
      <rect x="1" y="1" width="62" height="62" rx="16" fill="${meta.bg}"/>
      <g transform="translate(11,11) scale(1.75)" fill="none" stroke="#ffffff" stroke-width="2.15" stroke-linecap="round" stroke-linejoin="round">${glyph}</g>
    </svg>`;
  }

  window.WB_ICONS = { APP_ICONS, svg, renderAppIcon };
})();
