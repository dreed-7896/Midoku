// Runs before a video module's script. Provides the functions Sora modules expect on top of the
// native hooks: __log, __fetch, __atob, __btoa, __setTimeout, __clearTimeout.
(() => {
  const define = (name, value) => Object.defineProperty(globalThis, name, { value, writable: true, configurable: true, enumerable: false });
  const text = (value) => {
    if (typeof value === 'string') return value;
    if (value instanceof Error) return String(value);
    try { return JSON.stringify(value) ?? String(value); } catch { return String(value); }
  };
  const log = (...parts) => __log(parts.map(text).join(' '));
  define('console', { log, info: log, warn: log, error: log, debug: log });

  define('atob', (value) => __atob(String(value)));
  define('btoa', (value) => __btoa(String(value)));
  define('setTimeout', (fn, ms, ...args) => __setTimeout(() => fn(...args), Number(ms) || 0));
  define('clearTimeout', (id) => __clearTimeout(Number(id) || 0));

  const plainHeaders = (headers) => {
    const out = {};
    for (const [key, value] of Object.entries(headers ?? {})) if (value != null) out[key] = String(value);
    return out;
  };
  const request = (url, headers, method, body, redirect, encoding) => new Promise((resolve, reject) => {
    const payload = body == null ? null : typeof body === 'string' ? body : String(body) === '[object Object]' || Array.isArray(body) ? JSON.stringify(body) : String(body);
    __fetch(String(url), plainHeaders(headers), String(method || 'GET').toUpperCase(), payload, redirect !== false, String(encoding || 'utf-8'),
      (result, error) => error ? reject(new Error(error)) : resolve(result));
  });

  // Sora's old fetch resolves to the body itself, as a string.
  define('fetch', async (url, options) => {
    const full = options && ('headers' in options || 'method' in options || 'body' in options);
    const result = await (full
      ? request(url, options.headers, options.method, options.body)
      : request(url, options));
    return result.body;
  });
  // Scripts written for a real fetch call these on it.
  Object.defineProperty(String.prototype, 'text', { value: async function () { return String(this); }, configurable: true, writable: true });
  Object.defineProperty(String.prototype, 'json', { value: async function () { return JSON.parse(String(this)); }, configurable: true, writable: true });

  define('fetchv2', async (url, headers, method, body, redirect, encoding) => {
    const result = await request(url, headers, method, body, redirect, encoding);
    const lower = {};
    for (const [key, value] of Object.entries(result.headers)) lower[key.toLowerCase()] = value;
    const response = {
      status: result.status, ok: result.status >= 200 && result.status < 300, url: result.url,
      headers: { ...lower, ...result.headers }, _data: result.body,
      text: async () => result.body, json: async () => JSON.parse(result.body),
    };
    Object.defineProperty(response.headers, 'get', { value: (name) => lower[String(name).toLowerCase()] ?? null, enumerable: false });
    return response;
  });

  if (typeof URLSearchParams === 'undefined') {
    define('URLSearchParams', class URLSearchParams {
      constructor(init) {
        this.list = [];
        const decode = (part) => decodeURIComponent(part.replace(/\+/g, ' '));
        if (typeof init === 'string') {
          for (const part of init.replace(/^\?/, '').split('&')) {
            if (!part) continue;
            const at = part.indexOf('=');
            this.list.push(at < 0 ? [decode(part), ''] : [decode(part.slice(0, at)), decode(part.slice(at + 1))]);
          }
        } else if (Array.isArray(init)) this.list = init.map(([k, v]) => [String(k), String(v)]);
        else if (init) this.list = Object.entries(init).map(([k, v]) => [k, String(v)]);
      }
      append(k, v) { this.list.push([String(k), String(v)]); }
      set(k, v) { this.delete(k); this.append(k, v); }
      delete(k) { this.list = this.list.filter(([key]) => key !== k); }
      get(k) { return this.list.find(([key]) => key === k)?.[1] ?? null; }
      getAll(k) { return this.list.filter(([key]) => key === k).map(([, v]) => v); }
      has(k) { return this.list.some(([key]) => key === k); }
      toString() { return this.list.map(([k, v]) => `${encodeURIComponent(k)}=${encodeURIComponent(v)}`).join('&'); }
      [Symbol.iterator]() { return this.list[Symbol.iterator](); }
    });
  }

  // Calls one of the module's functions and reports exactly once: done(json, error, missing).
  define('__invoke', (name, argument, done) => {
    let fn;
    try { fn = (0, eval)(`typeof ${name} === 'function' ? ${name} : undefined`); } catch { fn = undefined; }
    if (!fn) { done(null, null, true); return; }
    (async () => fn(argument))().then(
      (value) => done(value == null ? null : typeof value === 'string' ? value : JSON.stringify(value), null, false),
      (error) => done(null, String(error?.message ?? error), false),
    );
  });
})();
