/* 简译 SimpleTranslate — popup 逻辑（开关为页面级：新页面默认不翻译） */
(() => {
  const $ = (id) => document.getElementById(id);
  let settings = { ...STL_DEFAULTS };
  let pageEnabled = false;   // 当前标签页是否已开启翻译

  function fillSelect(sel, selected) {
    sel.innerHTML = '';
    for (const lang of STL_LANGUAGES) {
      const opt = document.createElement('option');
      opt.value = lang.code;
      opt.textContent = lang.name;
      sel.appendChild(opt);
    }
    sel.value = STL_LANGUAGES.some((l) => l.code === selected) ? selected : 'auto';
  }

  function applyTheme(theme) {
    const root = document.documentElement;
    if (theme === 'light' || theme === 'dark') root.setAttribute('data-theme', theme);
    else root.removeAttribute('data-theme');
  }

  function render() {
    $('toggle').textContent = pageEnabled ? '关闭翻译' : '开启翻译';
    $('toggle').classList.toggle('on', pageEnabled);
    $('targetLang').value = settings.targetLang;
    $('sourceLang').value = settings.sourceLang;
    const radio = document.querySelector(`input[name="mode"][value="${settings.mode}"]`);
    if (radio) radio.checked = true;
  }

  async function save(patch) {
    await chrome.storage.local.set(patch);
    Object.assign(settings, patch);
    render();
  }

  async function getActiveTabId() {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    return tab && tab.id != null ? tab.id : null;
  }

  async function refreshPageState() {
    try {
      const id = await getActiveTabId();
      if (id == null) { pageEnabled = false; return; }
      const resp = await chrome.tabs.sendMessage(id, { type: 'stl-state' });
      pageEnabled = !!(resp && resp.enabled);
    } catch (e) {
      pageEnabled = false; // 该页面不支持注入（如 chrome://）
    }
    render();
  }

  async function togglePage() {
    try {
      const id = await getActiveTabId();
      if (id == null) return;
      const resp = await chrome.tabs.sendMessage(id, { type: 'stl-toggle' });
      pageEnabled = !!(resp && resp.enabled);
      render();
    } catch (e) { /* 该页面不支持翻译 */ }
  }

  async function checkConn() {
    const conn = $('conn');
    try {
      const ctrl = new AbortController();
      const timer = setTimeout(() => ctrl.abort(), 3000);
      const resp = await fetch(settings.endpoint.replace(/\/+$/, '') + '/models', {
        signal: ctrl.signal
      });
      clearTimeout(timer);
      if (resp.ok) {
        conn.textContent = '● 服务已连接';
        conn.className = 'conn ok';
      } else {
        throw new Error('HTTP ' + resp.status);
      }
    } catch (e) {
      conn.textContent = '● 服务未连接';
      conn.className = 'conn err';
    }
  }

  async function init() {
    fillSelect($('targetLang'), settings.targetLang);
    fillSelect($('sourceLang'), settings.sourceLang);

    const r = await chrome.storage.local.get(STL_DEFAULTS);
    settings = { ...STL_DEFAULTS, ...r };
    applyTheme(settings.theme);
    render();
    refreshPageState();
    checkConn();

    $('toggle').addEventListener('click', togglePage);
    $('targetLang').addEventListener('change', (e) => save({ targetLang: e.target.value }));
    $('sourceLang').addEventListener('change', (e) => save({ sourceLang: e.target.value }));
    document.querySelectorAll('input[name="mode"]').forEach((radio) => {
      radio.addEventListener('change', (e) => save({ mode: e.target.value }));
    });
    $('opts').addEventListener('click', (e) => {
      e.preventDefault();
      chrome.runtime.openOptionsPage();
    });
  }

  init();
})();
