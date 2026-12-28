/* 简译 SimpleTranslate — content script
 * 流水线：段落提取 → 智能过滤 → 视口优先队列 → 批量并发请求 → 持久缓存 → 双语渲染
 */
(() => {
  if (window.__stlLoaded) return;
  window.__stlLoaded = true;

  const SKIP_SEL = 'script,style,noscript,template,iframe,svg,canvas,video,audio,object,embed,' +
    'textarea,select,option,input,code,pre,kbd,samp,' +
    '.stl-translation,.stl-status,.notranslate,[notranslate],[aria-hidden="true"],' +
    '[contenteditable]:not([contenteditable="false"])';
  // 「只翻主内容区」时跳过的区域（导航/页眉/页脚/菜单等），对齐沉浸式翻译
  const MAIN_SKIP_SEL = 'nav,header,footer,aside,form,' +
    '[role="navigation"],[role="banner"],[role="search"],[role="menu"],[role="menubar"],[role="toolbar"]';
  const BLOCK_SEL = 'p,h1,h2,h3,h4,h5,h6,li,td,th,blockquote,figcaption,dt,dd';
  const LEAF_SEL = 'div,span,section,article,main,aside,header,footer,nav,a,button,' +
    'label,small,b,strong,em,i,u,h1,h2,h3,h4,h5,h6,p,li,td,th,dd,dt';

  const LETTER_RE = /[A-Za-z\u00C0-\u024F\u0400-\u04FF\u3040-\u30FF\u4E00-\u9FFF\uAC00-\uD7AF]/;
  const CJK_RE = /[\u4E00-\u9FFF\u3040-\u30FF\uAC00-\uD7AF]/;
  const MAX_LEN = 2000;      // 超长块截断
  const MIN_LEN = 2;         // 太短不翻
  const API_TIMEOUT = 120000;
  const CACHE_STORE_KEY = 'stl_cache_v1';
  const CACHE_MAX_ENTRIES = 3000;

  let settings = { ...STL_DEFAULTS };
  let runId = 0;             // 每次 clear/start 自增，作废旧请求
  let blockSeq = 0;
  let queue = [];            // [{el, text}]
  let active = 0;
  let controllers = new Set();
  let cancelled = false;
  let stats = { done: 0, total: 0, failed: 0 };
  let statusBar = null;
  let statusText = null;
  let statusTimer = null;
  let observer = null;
  let mutateTimer = null;
  let serviceDown = false;
  let pageEnabled = false;   // 当前页是否开启翻译（不持久化，新页面默认关闭）

  // ---------- 持久缓存 ----------
  let cacheStore = null;     // { [hash]: { t, ts } }
  let cacheDirty = false;
  let cacheFlushTimer = null;
  const pageCache = new Map();

  async function loadCache() {
    try {
      const r = await chrome.storage.local.get(CACHE_STORE_KEY);
      const v = r[CACHE_STORE_KEY];
      cacheStore = v && typeof v === 'object' ? v : {};
    } catch (e) {
      cacheStore = {};
    }
  }

  function cacheKeyOf(text) {
    const s = settings.sourceLang + '|' + settings.targetLang + '|' + text;
    let h = 5381;
    for (let i = 0; i < s.length; i++) h = ((h << 5) + h + s.charCodeAt(i)) | 0;
    return 'c' + (h >>> 0).toString(36);
  }

  function cacheGet(key) {
    if (!settings.cacheEnabled || !cacheStore) return null;
    const e = cacheStore[key];
    if (!e) return null;
    if (Date.now() - e.ts > settings.cacheTtlDays * 86400000) {
      delete cacheStore[key];
      cacheDirty = true;
      return null;
    }
    return e.t;
  }

  function cacheSet(key, text) {
    if (!settings.cacheEnabled) return;
    cacheStore[key] = { t: text, ts: Date.now() };
    cacheDirty = true;
    clearTimeout(cacheFlushTimer);
    cacheFlushTimer = setTimeout(flushCache, 2000);
  }

  async function flushCache() {
    if (!cacheDirty || !cacheStore) return;
    cacheDirty = false;
    const entries = Object.entries(cacheStore);
    if (entries.length > CACHE_MAX_ENTRIES) {
      entries.sort((a, b) => a[1].ts - b[1].ts);
      cacheStore = Object.fromEntries(entries.slice(entries.length - CACHE_MAX_ENTRIES + 500));
    }
    try {
      await chrome.storage.local.set({ [CACHE_STORE_KEY]: cacheStore });
    } catch (e) { /* 存储写入失败不影响翻译 */ }
  }

  // ---------- 工具 ----------
  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

  function visible(el) {
    return el.getClientRects().length > 0;
  }

  function isVisibleNow(el) {
    const r = el.getBoundingClientRect();
    const vh = window.innerHeight || document.documentElement.clientHeight;
    return r.bottom > 0 && r.top < vh;
  }

  function textOf(el) {
    return (el.textContent || '').replace(/\s+/g, ' ').trim();
  }

  function looksLikeTarget(text) {
    // 简单启发：源语言自动检测时，若文本已大量使用目标语言文字则跳过
    const t = settings.targetLang;
    if (t !== 'zh' && t !== 'zh-tw' && t !== 'ja' && t !== 'ko') return false;
    const letters = text.match(/[A-Za-z\u00C0-\u024F\u0400-\u04FF\u3040-\u30FF\u4E00-\u9FFF\uAC00-\uD7AF]/g);
    if (!letters || letters.length < 4) return false;
    const cjk = (text.match(CJK_RE) || []).length;
    return cjk / letters.length > 0.6;
  }

  function eligible(el) {
    if (el.dataset.stlId) return false;
    if (el.closest(SKIP_SEL)) return false;
    if (settings.mainOnly && el.closest(MAIN_SKIP_SEL)) return false;
    if (!visible(el)) return false;
    const t = textOf(el);
    if (t.length < MIN_LEN || t.length > 20000) return false;
    if (!LETTER_RE.test(t)) return false;
    if (settings.sameLangSkip && settings.sourceLang === 'auto' && looksLikeTarget(t)) return false;
    return true;
  }

  // ---------- 文本块提取 ----------
  function collectBlocks() {
    const out = [];
    const seen = new Set();

    // 1) 语义块：p/h1-*/li/td 等，且内部没有更深的语义块（避免嵌套重复）
    for (const el of document.querySelectorAll(BLOCK_SEL)) {
      if (seen.has(el) || !eligible(el)) continue;
      if (el.querySelector(BLOCK_SEL)) continue;
      seen.add(el);
      out.push(el);
    }

    // 2) 裸文本叶子元素（覆盖非语义化网页）：无元素子节点、
    //    且不在已入队块内、也没有语义块祖先（祖先会整体覆盖这段文字）
    for (const el of document.querySelectorAll(LEAF_SEL)) {
      if (el.children.length !== 0) continue;
      if (seen.has(el) || !eligible(el)) continue;
      let skip = false;
      for (let p = el.parentElement; p; p = p.parentElement) {
        if (seen.has(p) || p.matches(BLOCK_SEL) || p.matches(SKIP_SEL)) { skip = true; break; }
        if (p === document.documentElement) break;
      }
      if (skip) continue;
      seen.add(el);
      out.push(el);
    }

    return out;
  }

  // ---------- API 调用 ----------
  function langOf(code) {
    return STL_LANGUAGES.find((l) => l.code === code) || STL_LANGUAGES[0];
  }

  async function callApiRaw(prompt) {
    const body = {
      model: settings.model || 'local',
      messages: [{ role: 'user', content: prompt }],
      temperature: 0,
      max_tokens: 4096,
      stream: false
    };

    const ctrl = new AbortController();
    controllers.add(ctrl);
    const timer = setTimeout(() => ctrl.abort(), API_TIMEOUT);
    try {
      const url = settings.endpoint.replace(/\/+$/, '') + '/chat/completions';
      const resp = await fetch(url, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(body),
        signal: ctrl.signal
      });
      if (!resp.ok) throw new Error('HTTP ' + resp.status);
      const data = await resp.json();
      const content = data && data.choices && data.choices[0] &&
        data.choices[0].message && data.choices[0].message.content;
      if (!content || !content.trim()) throw new Error('空译文');
      return content.trim();
    } finally {
      clearTimeout(timer);
      controllers.delete(ctrl);
    }
  }

  // 单段请求（含一次重试），失败返回 null
  async function singleRequest(text, myRun) {
    for (let attempt = 0; attempt < 2; attempt++) {
      if (myRun !== runId || cancelled) return null;
      try {
        return await callApiRaw(stlBuildPrompt(langOf(settings.sourceLang), langOf(settings.targetLang), text));
      } catch (e) {
        if (myRun !== runId || cancelled || (e && e.name === 'AbortError')) return null;
        if (attempt === 0) await sleep(500);
      }
    }
    return null;
  }

  // 批量请求 prompt：编号行，要求按 [n] 格式返回
  function buildBatchPrompt(items) {
    const src = langOf(settings.sourceLang);
    const tgt = langOf(settings.targetLang);
    const target = (tgt && tgt.prompt) || 'Simplified Chinese';
    const head = src && src.prompt
      ? 'Translate the following ' + items.length + ' numbered lines from ' + src.prompt + ' to ' + target + '.'
      : 'Translate the following ' + items.length + ' numbered lines to ' + target + '.';
    const lines = items.map((it, i) => '[' + (i + 1) + '] ' + it.text).join('\n');
    return head + '\n' +
      'Reply with exactly one line per input, formatted as "[n] translated text". ' +
      'Do not add explanations, notes, or renumber.\n\n' + lines;
  }

  // 解析批量回复：按行首 [n] 切分
  function parseBatchReply(reply, count) {
    const out = new Array(count).fill(null);
    const matches = [...reply.matchAll(/^\[(\d+)\]\s*/gm)];
    for (let i = 0; i < matches.length; i++) {
      const n = parseInt(matches[i][1], 10);
      if (n < 1 || n > count || out[n - 1] !== null) continue;
      const start = matches[i].index + matches[i][0].length;
      const end = (i + 1 < matches.length) ? matches[i + 1].index : reply.length;
      const t = reply.slice(start, end).trim();
      if (t) out[n - 1] = t;
    }
    return out;
  }

  // ---------- 渲染 ----------
  function renderOk(el, translation) {
    stats.done++;
    updateStatus();
    if (settings.mode === 'replace') {
      if (el.dataset.stlOriginal === undefined) el.dataset.stlOriginal = el.textContent;
      el.dataset.stlState = 'replaced';
      el.textContent = translation;
    } else {
      const inline = getComputedStyle(el).display.indexOf('inline') === 0;
      const node = document.createElement(inline ? 'span' : 'div');
      node.className = 'stl-translation';
      node.dataset.stlTheme = settings.translationStyle === 'soft' ? 'soft' : 'native';
      node.textContent = translation;
      el.after(node);
      el.dataset.stlState = 'bilingual';
    }
  }

  function renderFail(el) {
    if (settings.mode === 'replace') return;  // 替换模式失败时保留原文
    const node = document.createElement('span');
    node.className = 'stl-translation stl-failed';
    node.textContent = '[翻译失败]';
    el.after(node);
  }

  // ---------- 状态条 ----------
  function ensureStatus() {
    if (statusBar) return;
    statusBar = document.createElement('div');
    statusBar.className = 'stl-status';
    statusText = document.createElement('span');
    statusText.className = 'stl-status-text';
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'stl-status-cancel';
    btn.textContent = '取消';
    btn.addEventListener('click', () => {
      cancelled = true;
      for (const c of controllers) { try { c.abort(); } catch (e) { /* ignore */ } }
      hideStatus();
    });
    statusBar.appendChild(statusText);
    statusBar.appendChild(btn);
    (document.body || document.documentElement).appendChild(statusBar);
  }

  function showStatus() {
    ensureStatus();
    clearTimeout(statusTimer);
    statusBar.style.display = 'flex';
    statusBar.classList.remove('stl-status-error');
    updateStatus();
  }

  function updateStatus() {
    if (!statusText) return;
    let t = '翻译中 ' + stats.done + '/' + stats.total;
    if (stats.failed) t += ' · 失败 ' + stats.failed;
    statusText.textContent = t + '…';
  }

  function finishStatus() {
    if (!statusBar) return;
    if (cancelled) {
      statusBar.style.display = 'none';
      return;
    }
    if (stats.done === 0 && stats.failed > 0) {
      statusText.textContent = '翻译失败：请确认 mt-tray 服务已启动（默认端口 1234）';
      statusBar.classList.add('stl-status-error');
    } else {
      statusText.textContent = '翻译完成 · ' + stats.done + ' 段';
      statusTimer = setTimeout(hideStatus, 2500);
    }
  }

  function hideStatus() {
    if (statusBar) statusBar.style.display = 'none';
  }

  // ---------- 翻译执行 ----------
  function markFail(el) {
    stats.failed++;
    renderFail(el);
    updateStatus();
  }

  // 处理一批（可能含缓存命中）：命中直接渲染，未命中走批量或单段
  async function processBatch(items, myRun) {
    const pending = [];
    for (const it of items) {
      if (myRun !== runId || cancelled) return;
      const pk = settings.sourceLang + '|' + settings.targetLang + '|' + it.text;
      if (pageCache.has(pk)) {
        const t0 = pageCache.get(pk);
        renderOk(it.el, it.truncated ? t0 + ' …' : t0);
        continue;
      }
      const ck = cacheKeyOf(it.text);
      const hit = cacheGet(ck);
      if (hit !== null) {
        pageCache.set(pk, hit);
        renderOk(it.el, it.truncated ? hit + ' …' : hit);
        continue;
      }
      pending.push(it);
    }
    if (pending.length === 0) return;

    const useBatch = settings.batchEnabled && pending.length > 1;
    if (useBatch) {
      let reply = null;
      try {
        reply = await callApiRaw(buildBatchPrompt(pending));
      } catch (e) {
        if (myRun !== runId || cancelled || (e && e.name === 'AbortError')) return;
      }
      if (reply) {
        const results = parseBatchReply(reply, pending.length);
        for (let i = 0; i < pending.length; i++) {
          if (myRun !== runId || cancelled) return;
          const it = pending[i];
          const t = results[i];
          if (t) {
            renderDone(it, t);
          } else {
            const r = await singleRequest(it.text, myRun);
            if (r) renderDone(it, r); else markFail(it.el);
          }
        }
        return;
      }
      // 批量请求失败：逐段降级
    }

    for (const it of pending) {
      if (myRun !== runId || cancelled) return;
      const r = await singleRequest(it.text, myRun);
      if (r) renderDone(it, r); else markFail(it.el);
    }
  }

  function remember(it, translation) {
    pageCache.set(settings.sourceLang + '|' + settings.targetLang + '|' + it.text, translation);
    cacheSet(cacheKeyOf(it.text), translation);
  }

  // 渲染一条已翻译结果（截断段补省略号）
  function renderDone(it, translation) {
    remember(it, translation);
    renderOk(it.el, it.truncated ? translation + ' …' : translation);
  }

  function pump() {
    if (serviceDown) { finishStatus(); return; }
    const myRun = runId;
    const limit = Math.max(1, Math.min(8, settings.concurrency || 3));
    while (active < limit && queue.length > 0 && myRun === runId && !cancelled && !serviceDown) {
      const batch = [];
      let chars = 0;
      const maxBatch = Math.max(1, Math.min(20, settings.batchSize || 8));
      const maxChars = settings.maxBatchChars || 3000;
      while (queue.length > 0 && batch.length < maxBatch) {
        const it = queue[0];
        if (batch.length > 0 && chars + it.text.length > maxChars) break;
        batch.push(queue.shift());
        chars += it.text.length;
      }
      active++;
      processBatch(batch, myRun).finally(() => {
        active--;
        pump();
      });
    }
    if (myRun !== runId) return;
    if (stats.done === 0 && stats.failed >= 2) serviceDown = true;
    if (queue.length === 0 && active === 0 && stats.total > 0 && !serviceDown) {
      finishStatus();
    }
  }

  // 视口内未处理段落提到队首（滚动时调用）
  function reprioritize() {
    if (!settings.viewportFirst || cancelled || serviceDown) return;
    const front = [];
    const rest = [];
    let moved = false;
    for (const it of queue) {
      if (isVisibleNow(it.el)) { front.push(it); moved = true; }
      else rest.push(it);
    }
    if (moved) queue = front.concat(rest);
  }

  let scrollThrottled = false;
  window.addEventListener('scroll', () => {
    if (scrollThrottled) return;
    scrollThrottled = true;
    setTimeout(() => { scrollThrottled = false; reprioritize(); }, 400);
  }, { passive: true });

  function start() {
    const blocks = collectBlocks();
    if (blocks.length === 0) return;
    stats = { done: 0, total: blocks.length, failed: 0 };
    serviceDown = false;
    cancelled = false;
    const items = blocks.map((el) => {
      el.dataset.stlId = String(++blockSeq);
      const raw = textOf(el);
      return { el, text: raw.slice(0, MAX_LEN), truncated: raw.length > MAX_LEN };
    });
    // 视口优先：可见段排前面
    if (settings.viewportFirst) {
      const front = items.filter((it) => isVisibleNow(it.el));
      const rest = items.filter((it) => !isVisibleNow(it.el));
      queue = front.concat(rest);
    } else {
      queue = items;
    }
    showStatus();
    pump();
    ensureObserver();
  }

  function clearAll() {
    runId++;
    cancelled = true;
    queue = [];
    for (const c of controllers) { try { c.abort(); } catch (e) { /* ignore */ } }
    controllers.clear();
    pageCache.clear();

    document.querySelectorAll('.stl-translation').forEach((n) => n.remove());
    document.querySelectorAll('[data-stl-state="replaced"]').forEach((el) => {
      if (el.dataset.stlOriginal !== undefined) el.textContent = el.dataset.stlOriginal;
      delete el.dataset.stlOriginal;
      delete el.dataset.stlState;
    });
    document.querySelectorAll('[data-stl-id]').forEach((el) => { delete el.dataset.stlId; });

    stats = { done: 0, total: 0, failed: 0 };
    serviceDown = false;
    hideStatus();
  }

  // ---------- SPA 动态内容 ----------
  function ensureObserver() {
    if (observer || !document.body) return;
    observer = new MutationObserver(() => {
      clearTimeout(mutateTimer);
      mutateTimer = setTimeout(onMutate, 1000);
    });
    observer.observe(document.body, { childList: true, subtree: true });
  }

  function onMutate() {
    if (!pageEnabled || serviceDown || cancelled || runId === 0) return;
    const fresh = collectBlocks();   // 已标记过的会被 eligible 跳过
    if (fresh.length === 0) return;
    stats.total += fresh.length;
    for (const el of fresh) {
      el.dataset.stlId = String(++blockSeq);
      const raw = textOf(el);
      queue.push({ el, text: raw.slice(0, MAX_LEN), truncated: raw.length > MAX_LEN });
    }
    showStatus();
    pump();
  }

  // ---------- 设置应用 ----------
  let settingsLoaded = false;

  function refreshSettings() {
    return chrome.storage.local.get(STL_DEFAULTS).then((r) => {
      const prev = settings;
      settings = { ...STL_DEFAULTS, ...r };
      settingsLoaded = true;
      return prev;
    });
  }

  chrome.storage.onChanged.addListener((changes, area) => {
    if (area !== 'local') return;
    refreshSettings().then((prev) => {
      if (!pageEnabled) return;
      const needsRestart =
        prev.mode !== settings.mode ||
        prev.targetLang !== settings.targetLang ||
        prev.sourceLang !== settings.sourceLang ||
        prev.endpoint !== settings.endpoint;
      if (needsRestart) { clearAll(); start(); }
      // 仅并发数等无关设置变化：不打断当前翻译，pump 会读到新值
    });
  });

  // 新页面默认不翻译；仅加载设置与缓存，等用户在弹窗里点击开关
  Promise.all([refreshSettings(), loadCache()]).catch(() => {});

  chrome.runtime.onMessage.addListener((msg, _sender, sendResponse) => {
    if (msg && msg.type === 'stl-state') {
      sendResponse({ enabled: pageEnabled });
      return false;
    }
    if (msg && msg.type === 'stl-toggle') {
      (async () => {
        if (!settingsLoaded) { try { await refreshSettings(); } catch (e) { /* 用默认值 */ } }
        pageEnabled = !pageEnabled;
        clearAll();
        if (pageEnabled) start();
        sendResponse({ enabled: pageEnabled });
      })();
      return true; // 异步响应
    }
    return false;
  });
})();
