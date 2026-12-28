/* 简译 SimpleTranslate — 设置页逻辑 */
(() => {
  const $ = (id) => document.getElementById(id);
  let settings = { ...STL_DEFAULTS };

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

  function render() {
    $('endpoint').value = settings.endpoint;
    $('model').value = settings.model;
    fillSelect($('sourceLang'), settings.sourceLang);
    fillSelect($('targetLang'), settings.targetLang);
    $('mode').value = settings.mode;
    $('concurrency').value = settings.concurrency;
    $('batchEnabled').checked = settings.batchEnabled;
    $('batchSize').value = settings.batchSize;
    $('viewportFirst').checked = settings.viewportFirst;
    $('cacheEnabled').checked = settings.cacheEnabled;
    $('cacheTtlDays').value = settings.cacheTtlDays;
    $('sameLangSkip').checked = settings.sameLangSkip;
    $('mainOnly').checked = settings.mainOnly;
    $('translationStyle').value = settings.translationStyle;
    $('theme').value = settings.theme;
  }

  function applyTheme(theme) {
    const root = document.documentElement;
    if (theme === 'light' || theme === 'dark') root.setAttribute('data-theme', theme);
    else root.removeAttribute('data-theme');
  }

  function msg(text, cls) {
    const el = $('msg');
    el.textContent = text;
    el.className = cls || '';
  }

  function clampInt(value, min, max, fallback) {
    const n = parseInt(value, 10);
    if (Number.isNaN(n)) return fallback;
    return Math.max(min, Math.min(max, n));
  }

  function readForm() {
    return {
      endpoint: $('endpoint').value.trim() || STL_DEFAULTS.endpoint,
      model: $('model').value.trim() || 'local',
      sourceLang: $('sourceLang').value,
      targetLang: $('targetLang').value,
      mode: $('mode').value,
      concurrency: Math.max(1, Math.min(8, parseInt($('concurrency').value, 10) || 3)),
      batchEnabled: $('batchEnabled').checked,
      batchSize: clampInt($('batchSize').value, 1, 20, 8),
      viewportFirst: $('viewportFirst').checked,
      cacheEnabled: $('cacheEnabled').checked,
      cacheTtlDays: clampInt($('cacheTtlDays').value, 1, 30, 7),
      sameLangSkip: $('sameLangSkip').checked,
      mainOnly: $('mainOnly').checked,
      translationStyle: $('translationStyle').value,
      theme: $('theme').value
    };
  }

  async function init() {
    const r = await chrome.storage.local.get(STL_DEFAULTS);
    settings = { ...STL_DEFAULTS, ...r };
    render();
    applyTheme(settings.theme);
    $('theme').addEventListener('change', (e) => applyTheme(e.target.value));

    $('save').addEventListener('click', async () => {
      const patch = readForm();
      await chrome.storage.local.set(patch);
      settings = { ...settings, ...patch };
      msg('已保存，即时生效', 'ok');
    });

    $('test').addEventListener('click', async () => {
      msg('测试中…');
      const endpoint = readForm().endpoint;
      try {
        const ctrl = new AbortController();
        const timer = setTimeout(() => ctrl.abort(), 5000);
        const resp = await fetch(endpoint.replace(/\/+$/, '') + '/models', {
          signal: ctrl.signal
        });
        clearTimeout(timer);
        if (!resp.ok) throw new Error('HTTP ' + resp.status);
        const data = await resp.json();
        const ids = (data.data || []).map((m) => m.id).join(', ') || '（无模型信息）';
        msg('连接成功：' + ids, 'ok');
      } catch (e) {
        msg('连接失败：' + (e.message || e) + '（请确认 mt-tray 已启动）', 'err');
      }
    });

    $('reset').addEventListener('click', async () => {
      await chrome.storage.local.set(STL_DEFAULTS);
      settings = { ...STL_DEFAULTS };
      render();
      msg('已恢复默认', 'ok');
    });
  }

  init();
})();