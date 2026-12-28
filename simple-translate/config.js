/* 简译 SimpleTranslate — 共享配置（content / popup / options 共用） */

const STL_DEFAULTS = {
  sourceLang: 'auto',      // 源语言（auto = 自动检测）
  targetLang: 'zh',        // 目标语言
  mode: 'bilingual',       // bilingual = 段落对照 | replace = 整页替换
  concurrency: 3,          // 并发请求数
  endpoint: 'http://127.0.0.1:1234/v1',  // OpenAI 兼容接口地址（mt-tray）
  model: 'local',          // 模型名（mt-tray 会忽略，随便填）
  batchEnabled: true,      // 批量翻译：多段合并为一次请求
  batchSize: 8,            // 每批段数（1–20）
  maxBatchChars: 3000,     // 每批最大字符数
  viewportFirst: true,     // 视口优先：先翻译可见段落
  cacheEnabled: true,      // 持久化翻译缓存
  cacheTtlDays: 7,         // 缓存有效期（天）
  sameLangSkip: true,      // 跳过已是目标语言的段落
  mainOnly: true,          // 只翻译主要内容区（跳过导航/页眉/页脚/菜单等）
  translationStyle: 'native', // 译文样式：native 自然（跟随原文）/ soft 柔和背景
  theme: 'auto'            // 界面主题：auto 跟随系统 / light 浅色 / dark 深色
};

const STL_LANGUAGES = [
  { code: 'auto',  name: '自动检测',     prompt: '' },
  { code: 'zh',    name: '中文（简体）', prompt: 'Simplified Chinese' },
  { code: 'zh-tw', name: '中文（繁體）', prompt: 'Traditional Chinese' },
  { code: 'en',    name: '英语',         prompt: 'English' },
  { code: 'ja',    name: '日语',         prompt: 'Japanese' },
  { code: 'ko',    name: '韩语',         prompt: 'Korean' },
  { code: 'fr',    name: '法语',         prompt: 'French' },
  { code: 'de',    name: '德语',         prompt: 'German' },
  { code: 'es',    name: '西班牙语',     prompt: 'Spanish' },
  { code: 'ru',    name: '俄语',         prompt: 'Russian' }
];

/* 拼翻译 prompt。源语言为 auto 时不写源语言。 */
function stlBuildPrompt(src, tgt, text) {
  const target = (tgt && tgt.prompt) || 'Simplified Chinese';
  const head = src && src.prompt
    ? 'Translate ' + src.prompt + ' to ' + target
    : 'Translate the following text to ' + target;
  return head + ':\n' + text;
}
