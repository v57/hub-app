//
//  JS bootstrap.swift
//  Hub
//
//  The JavaScript side: `hub`, what a service calls, and `__hub`, how Hub calls the service. It runs before the service's
//  own code in its page. What it asks for ends in `JS functions.swift`.
//

enum JSBootstrap {
  /// `%INFO%` is `{ id, revision, device }`
  static let source = #"""
    (() => {
      'use strict';
      const handler = webkit.messageHandlers.hub;
      const info = %INFO%;
      const ask = async (op, args = {}) => {
        try { return await handler.postMessage({ op, args }); } catch (e) {
          const text = String(e?.message ?? e);
          let detail; try { detail = JSON.parse(text); } catch {}
          throw Object.assign(new Error(detail?.message ?? text), detail?.code ? { code: detail.code } : {});
        }
      };
      const base64 = async blob => {
        const url = await new Promise((ok, no) => { const r = new FileReader(); r.onload = () => ok(r.result); r.onerror = () => no(r.error); r.readAsDataURL(blob); });
        return url.slice(url.indexOf(',') + 1);
      };
      // Text goes as it is, bytes as base64: the bridge knows no binary
      const content = async data => typeof data === 'string' ? { text: data } : { base64: await base64(data instanceof Blob ? data : new Blob([data])) };
      const bytes = text => Uint8Array.from(atob(text), c => c.charCodeAt(0));
      const encode = path => String(path).split('/').map(encodeURIComponent).join('/');
      // A function goes to a page as its source, so it sees the page and not the service
      const source = f => { if (typeof f !== 'function' && typeof f !== 'string') throw new TypeError('a function or its source is needed'); return String(f); };
      const text = value => { try { return typeof value === 'string' ? value : value instanceof Error ? value.stack ? `${value.message}\n${value.stack}` : value.message : JSON.stringify(value) ?? String(value); } catch { return String(value); } };

      class Page {
        #id;
        constructor(id) { this.#id = id; }
        async run(f, ...args) {
          const value = await ask('web.run', { page: this.#id, source: source(f), args: JSON.stringify(args) });
          return value == null ? undefined : JSON.parse(value);
        }
        resize(size) { return ask('web.resize', { page: this.#id, ...size }); }
        snapshot(to, options = {}) { return ask('web.snapshot', { ...options, page: this.#id, to }); }
        errors() { return ask('web.errors', { page: this.#id }); }
        async *record({ draw, frames, ...options }) {
          const recording = await ask('web.record', { ...options, page: this.#id, draw: source(draw), frames: JSON.stringify(frames) });
          try {
            for (let progress; (progress = await ask('web.progress', { recording }));) yield progress;
          } finally { await ask('web.stop', { recording }).catch(() => {}); }
        }
        close() { return ask('web.close', { page: this.#id }); }
      }

      const hub = {
        id: info.id, revision: info.revision,
        device: Object.freeze({ ...info.device, status: () => ask('device.status') }),
        log: (...values) => { ask('log', { text: values.map(text).join(' ') }).catch(() => {}); },
        files: {
          fetch: files => ask('files.fetch', { files: Array.isArray(files) ? files : [files] }),
          async read(path, as = 'text') {
            // A browser goes up at `..` before it asks
            const r = String(path).split('/').some(p => p === '..' || p === '.') ? { ok: false } : await fetch('/.files/' + encode(path));
            if (!r.ok) throw Object.assign(new Error(`no file ${path}`), { code: 'not_found' });
            return as === 'json' ? r.json() : as === 'data' ? new Uint8Array(await r.arrayBuffer()) : as === 'blob' ? r.blob() : r.text();
          },
          write: async (path, data) => ask('files.write', { path, ...await content(data) }),
          list: () => ask('files.list'),
          remove: path => ask('files.remove', { path }),
        },
        async fetch(url, { method, headers, body } = {}) {
          const r = await ask('fetch', { url: String(url), method, headers: headers && Object.fromEntries(new Headers(headers)), body: body == null ? undefined : await content(body) });
          const data = bytes(r.base64);
          return { ok: r.status >= 200 && r.status < 300, status: r.status, headers: new Headers(r.headers), data, text: () => new TextDecoder().decode(data), json: () => JSON.parse(new TextDecoder().decode(data)) };
        },
        upload: (path, url, { method, headers } = {}) => ask('upload', { path, url: String(url), method, headers: headers && Object.fromEntries(new Headers(headers)) }),
        image: { encode: (from, to, options = {}) => ask('image.encode', { ...options, from, to }), isSensitive: path => ask('image.sensitive', { path }) },
        video: { encode: (from, to, options = {}) => ask('video.encode', { ...options, from, to }) },
        text: { translate: (value, { from, to }) => ask('text.translate', { text: value, from, to }) },
        llm: { chat: messages => ask('llm.chat', { messages: typeof messages === 'string' ? [{ role: 'user', content: messages }] : messages }) },
        web: { open: async (path, options = {}) => new Page(await ask('web.open', { ...options, path, ready: options.ready && source(options.ready) })) },
      };
      for (const key of ['files', 'image', 'video', 'text', 'llm', 'web']) Object.freeze(hub[key]);
      Object.defineProperty(globalThis, 'hub', { value: Object.freeze(hub) });
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) console[level] = hub.log;

      let service, controller;
      const failure = e => JSON.stringify({ message: e instanceof Error ? e.message || e.name : text(e), code: typeof e?.code === 'string' ? e.code : undefined, stack: e?.stack });
      Object.defineProperty(globalThis, '__hub', { value: Object.freeze({
        async load(main) { try { service = await import(new URL(main, location.href).href); return null; } catch (e) { return failure(e); } },
        async run(name, input, stream) {
          controller = new AbortController();
          try {
            const f = service[name];
            if (typeof f !== 'function') throw new Error(`${name} isn't a function the service exports`);
            const result = f(input === null ? undefined : JSON.parse(input), { signal: controller.signal });
            if (stream) {
              if (typeof result?.[Symbol.asyncIterator] !== 'function' && typeof result?.[Symbol.iterator] !== 'function') throw new Error(`${name} is a stream in service.json, so it has to be an async function*`);
              for await (const value of result) await ask('yield', { value: JSON.stringify(value ?? null) });
              return { value: null };
            }
            if (typeof result?.[Symbol.asyncIterator] === 'function') throw new Error(`${name} is an async function*, so it needs "stream": true in service.json`);
            return { value: JSON.stringify((await result) ?? null) };
          } catch (e) { return { failure: failure(e) }; } finally { controller = undefined; }
        },
        abort() { controller?.abort(Object.assign(new Error('cancelled'), { code: 'cancelled' })); },
      }) });
    })();
    """#
  /// No page of a service reaches the network: only its own scheme
  static let policy = "default-src hub-js: data: blob: 'unsafe-inline' 'unsafe-eval'; connect-src hub-js: data: blob:; form-action 'none'"
  static let page = "<!doctype html><meta charset=utf-8><title>Hub</title>"
  /// WebRTC goes past content rules
  static let withoutPeers = "for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'WebTransport']) try { delete globalThis[name]; } catch {}"
}
