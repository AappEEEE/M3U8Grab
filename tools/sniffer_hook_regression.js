'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const scriptPath = path.join(__dirname, '../Sources/App/Resources/injected.js');
const injectedSource = fs.readFileSync(scriptPath, 'utf8');
const largePlaylist = '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:4\n'
  + '#EXTINF:4.0,\nsegment.ts\n'.repeat(4000);

let passed = 0;
function test(name, body) {
  body();
  passed += 1;
  console.log(`ok ${passed} - ${name}`);
}

function createEnvironment() {
  const windowListeners = new Map();
  const documentListeners = new Map();
  const messages = [];
  const timeouts = new Map();
  const intervals = new Map();
  let nextTimerID = 1;
  let nativeFetchCalls = 0;
  let nativeXHROpens = 0;
  let nativeXHRSend = 0;

  function addListener(registry, type, listener) {
    if (!registry.has(type)) { registry.set(type, []); }
    registry.get(type).push(listener);
  }

  function fireListener(registry, type, event) {
    for (const listener of registry.get(type) || []) { listener(event); }
  }

  function fakeSetTimeout(callback, delay) {
    const id = nextTimerID++;
    timeouts.set(id, { callback, delay });
    return id;
  }
  function fakeClearTimeout(id) { timeouts.delete(id); }
  function fakeSetInterval(callback, delay) {
    const id = nextTimerID++;
    intervals.set(id, { callback, delay });
    return id;
  }
  function fakeClearInterval(id) { intervals.delete(id); }

  class FakeMutationObserver {
    static instances = [];
    constructor(callback) {
      this.callback = callback;
      this.disconnectCount = 0;
      FakeMutationObserver.instances.push(this);
    }
    observe(options) { this.options = options; }
    disconnect() { this.disconnectCount += 1; }
  }

  class FakePerformanceObserver {
    static instances = [];
    constructor(callback) {
      this.callback = callback;
      this.disconnectCount = 0;
      FakePerformanceObserver.instances.push(this);
    }
    observe(options) { this.options = options; }
    disconnect() { this.disconnectCount += 1; }
  }

  class FakeHeaders {
    constructor(values) {
      this.values = new Map();
      for (const [key, value] of Object.entries(values || {})) {
        this.values.set(key.toLowerCase(), String(value));
      }
    }
    get(name) { return this.values.get(String(name).toLowerCase()) || null; }
  }

  class FakeReader {
    constructor(text) {
      this.text = text;
      this.position = 0;
      this.readCount = 0;
      this.cancelCount = 0;
      this.finished = false;
    }
    read() {
      this.readCount += 1;
      if (this.finished || this.position >= this.text.length) {
        return Promise.resolve({ value: undefined, done: true });
      }
      // 一次给出完整正文，生产代码必须自行截到 64 KiB，而不是依赖测试预先截断。
      const value = new TextEncoder().encode(this.text.slice(this.position));
      this.position = this.text.length;
      return Promise.resolve({ value, done: false });
    }
    cancel() {
      this.cancelCount += 1;
      this.finished = true;
      return Promise.resolve();
    }
  }

  class FakeResponse {
    constructor(url, headers, bodyText) {
      this.url = url;
      this.headers = new FakeHeaders(headers);
      this.bodyText = bodyText;
      this.body = { getReader: () => new FakeReader(this.bodyText) };
      this.lastReader = null;
      this.cloneCount = 0;
      this.clones = [];
      this.textConsumed = false;
    }
    clone() {
      this.cloneCount += 1;
      const clone = new FakeResponse(this.url, Object.fromEntries(this.headers.values), this.bodyText);
      // 保留可观测 reader：hook 只能读取 clone，不能读取原响应的 reader。
      const originalGetReader = clone.body.getReader;
      clone.body.getReader = () => {
        clone.lastReader = originalGetReader();
        return clone.lastReader;
      };
      this.clones.push(clone);
      return clone;
    }
    text() {
      if (this.textConsumed) { return Promise.reject(new Error('response body already consumed')); }
      this.textConsumed = true;
      return Promise.resolve(this.bodyText);
    }
  }

  const document = {
    title: 'VM 集成播放器',
    readyState: 'complete',
    visibilityState: 'visible',
    documentElement: { nodeName: 'HTML' },
    querySelectorAll() { return []; },
    addEventListener(type, listener) { addListener(documentListeners, type, listener); }
  };

  class FakeElement {
    setAttribute(name, value) {
      if (!this.attributes) { this.attributes = {}; }
      this.attributes[name] = String(value);
    }
  }
  class FakeMediaElement {
    get src() { return this._src || ''; }
    set src(value) { this._src = String(value); }
  }
  // HTMLSourceElement 在真实 DOM 中有自己的 src descriptor，而不是继承 HTMLMediaElement。
  class FakeSourceElement {
    get src() { return this._src || ''; }
    set src(value) { this._src = String(value); }
  }

  class FakeXHR {
    constructor() {
      this.listeners = new Map();
      this.responseType = '';
      this.responseText = undefined;
      this.responseHeaders = {};
    }
    open(method, url) {
      nativeXHROpens += 1;
      this.method = method;
      this.requestURL = url;
      this.responseURL = new URL(url, window.location.href).href;
    }
    addEventListener(type, listener) { addListener(this.listeners, type, listener); }
    getResponseHeader(name) {
      const key = Object.keys(this.responseHeaders).find(
        candidate => candidate.toLowerCase() === String(name).toLowerCase()
      );
      return key ? this.responseHeaders[key] : null;
    }
    send() {
      nativeXHRSend += 1;
      this.responseHeaders = {
        'content-type': 'video/mp4',
        'content-length': '4096',
        'content-disposition': 'attachment; filename="movie.mp4"',
        'accept-ranges': 'bytes'
      };
      Promise.resolve().then(() => fireListener(this.listeners, 'load', { target: this }));
    }
  }

  const nativeOpen = FakeXHR.prototype.open;
  const nativeSend = FakeXHR.prototype.send;
  const nativeSetAttribute = FakeElement.prototype.setAttribute;
  const nativeMediaSrc = Object.getOwnPropertyDescriptor(FakeMediaElement.prototype, 'src');
  const nativeSourceSrc = Object.getOwnPropertyDescriptor(FakeSourceElement.prototype, 'src');

  const window = {
    document,
    location: new URL('https://app.example/player?id=9'),
    XMLHttpRequest: FakeXHR,
    Element: FakeElement,
    HTMLMediaElement: FakeMediaElement,
    HTMLSourceElement: FakeSourceElement,
    MutationObserver: FakeMutationObserver,
    PerformanceObserver: FakePerformanceObserver,
    performance: { getEntriesByType() { return []; } },
    addEventListener(type, listener) { addListener(windowListeners, type, listener); },
    setTimeout: fakeSetTimeout,
    clearTimeout: fakeClearTimeout,
    setInterval: fakeSetInterval,
    clearInterval: fakeClearInterval,
    webkit: {
      messageHandlers: {
        m3u8grab: {
          postMessage(message) {
            // 模拟 WK 的 structured clone，避免测试意外共享可变对象。
            messages.push(JSON.parse(JSON.stringify(message)));
          }
        }
      }
    }
  };

  function nativeFetch(input) {
    nativeFetchCalls += 1;
    const raw = typeof input === 'string' ? input : input.url;
    const url = new URL(raw, window.location.href).href;
    const headers = { 'content-type': 'text/plain' };
    if (nativeFetchCalls === 2) {
      headers['content-length'] = String(Buffer.byteLength(largePlaylist));
      headers['content-disposition'] = 'attachment; filename="live.m3u8"';
      headers['accept-ranges'] = 'bytes';
    }
    return Promise.resolve(new FakeResponse(url, headers, largePlaylist));
  }
  window.fetch = nativeFetch;

  const context = vm.createContext({
    window,
    document,
    performance: window.performance,
    MutationObserver: FakeMutationObserver,
    PerformanceObserver: FakePerformanceObserver,
    XMLHttpRequest: FakeXHR,
    Element: FakeElement,
    HTMLMediaElement: FakeMediaElement,
    HTMLSourceElement: FakeSourceElement,
    URL,
    TextDecoder,
    TextEncoder,
    console,
    setTimeout: fakeSetTimeout,
    clearTimeout: fakeClearTimeout,
    setInterval: fakeSetInterval,
    clearInterval: fakeClearInterval
  });

  function evaluate() {
    vm.runInContext(injectedSource, context, { filename: scriptPath });
  }

  function runOnlyTimeout() {
    assert.equal(timeouts.size, 1, '批处理只应留下一个 flush timeout');
    const [id, timer] = timeouts.entries().next().value;
    timeouts.delete(id);
    timer.callback();
  }

  return {
    window,
    FakeXHR,
    FakeMutationObserver,
    FakePerformanceObserver,
    FakeResponse,
    nativeFetch,
    nativeOpen,
    nativeSend,
    nativeSetAttribute,
    nativeMediaSrc,
    nativeSourceSrc,
    messages,
    timeouts,
    intervals,
    evaluate,
    runOnlyTimeout,
    firePageHide(persisted) { fireListener(windowListeners, 'pagehide', { persisted }); },
    get nativeFetchCalls() { return nativeFetchCalls; },
    get nativeXHROpens() { return nativeXHROpens; },
    get nativeXHRSend() { return nativeXHRSend; }
  };
}

async function drainMicrotasks() {
  // reader/read/cancel/TextDecoder 与 XHR load 都是微任务；flush timer 仍由测试显式控制。
  for (let i = 0; i < 12; i++) { await Promise.resolve(); }
}

async function main() {
  const env = createEnvironment();
  const { window } = env;

  env.evaluate();
  const wrappedFetch = window.fetch;
  const wrappedOpen = env.FakeXHR.prototype.open;
  const wrappedSend = env.FakeXHR.prototype.send;
  const wrappedSetAttribute = window.Element.prototype.setAttribute;

  test('真实脚本安装 fetch/XHR/media hooks、observer 与低频 timer', () => {
    assert.equal(window.__m3u8grabInstalled, true);
    assert.notEqual(wrappedFetch, env.nativeFetch);
    assert.notEqual(wrappedOpen, env.nativeOpen);
    assert.notEqual(wrappedSend, env.nativeSend);
    assert.notEqual(wrappedSetAttribute, env.nativeSetAttribute);
    assert.equal(env.FakeMutationObserver.instances.length, 1);
    assert.equal(env.FakePerformanceObserver.instances.length, 1);
    assert.equal(env.intervals.size, 1);
    assert.equal([...env.intervals.values()][0].delay, 15000);
  });

  env.evaluate();
  test('同一 window 重复执行不会重复包装或增加 observer/timer', () => {
    assert.equal(window.fetch, wrappedFetch);
    assert.equal(env.FakeXHR.prototype.open, wrappedOpen);
    assert.equal(env.FakeXHR.prototype.send, wrappedSend);
    assert.equal(window.Element.prototype.setAttribute, wrappedSetAttribute);
    assert.equal(env.FakeMutationObserver.instances.length, 1);
    assert.equal(env.FakePerformanceObserver.instances.length, 1);
    assert.equal(env.intervals.size, 1);
  });

  const firstResponse = await window.fetch('HTTPS://Media.Example:443/api/load?id=1#first');
  const secondResponse = await window.fetch('https://media.example/api/load?id=1#second');
  const xhr = new window.XMLHttpRequest();
  xhr.open('GET', 'https://cdn.example/video?id=7');
  xhr.send();
  await drainMicrotasks();

  const firstOriginalText = await firstResponse.text();
  const secondOriginalText = await secondResponse.text();
  test('无后缀 text/plain fetch 通过 #EXTM3U 入列，64 KiB clone 读取不消费原响应', () => {
    assert.equal(env.nativeFetchCalls, 2);
    assert.equal(firstResponse.cloneCount, 1);
    assert.equal(firstResponse.clones[0].lastReader.cancelCount, 1);
    assert.equal(firstResponse.bodyText.length > 65536, true);
    assert.equal(firstOriginalText, largePlaylist);
    assert.equal(secondOriginalText, largePlaylist);
  });

  // 上面的异步断言已真实 await；后续只检查已经完成的 WK batch 状态。
  env.runOnlyTimeout();
  test('多个 fetch/XHR 事件仅发送一个 version 2 batch，且包含两条去重后的流', () => {
    assert.equal(env.messages.length, 1);
    assert.equal(env.messages[0].type, 'batch');
    assert.equal(env.messages[0].version, 2);
    assert.equal(env.messages[0].streams.length, 2);
    assert.equal(env.timeouts.size, 0);
  });

  const hls = env.messages[0].streams.find(stream => stream.kind === 'hls');
  const video = env.messages[0].streams.find(stream => stream.kind === 'file');

  test('canonical 重复响应合并为一条 HLS，首个 MIME 与后续长度/文件名/Range 均保留', () => {
    assert.ok(hls);
    assert.equal(hls.url, 'https://media.example/api/load?id=1');
    assert.equal(hls.category, 'manifest');
    assert.equal(hls.contentType, 'text/plain');
    assert.equal(hls.contentLength, Buffer.byteLength(largePlaylist));
    assert.equal(hls.contentDisposition, 'attachment; filename="live.m3u8"');
    assert.equal(hls.fileName, 'live.m3u8');
    assert.equal(hls.acceptRanges, 'bytes');
    assert.equal(hls.source, 'fetch-response');
    assert.equal(hls.pageTitle, 'VM 集成播放器');
  });

  test('XHR 无后缀视频保留 MIME、长度、Content-Disposition 和 Range 元数据', () => {
    assert.ok(video);
    assert.equal(video.url, 'https://cdn.example/video?id=7');
    assert.equal(video.category, 'video');
    assert.equal(video.contentType, 'video/mp4');
    assert.equal(video.contentLength, 4096);
    assert.equal(video.fileName, 'movie.mp4');
    assert.equal(video.acceptRanges, 'bytes');
    assert.equal(video.source, 'xhr-response');
    assert.equal(env.nativeXHROpens, 1);
    assert.equal(env.nativeXHRSend, 1);
  });

  const mutationObserver = env.FakeMutationObserver.instances[0];
  const performanceObserver = env.FakePerformanceObserver.instances[0];
  // 模拟页面在本脚本之后安装自己的 media src setter；cleanup 不得把它覆盖掉。
  const latePageSetter = function (value) {
    this._src = `late-page:${value}`;
  };
  Object.defineProperty(window.HTMLMediaElement.prototype, 'src', {
    ...Object.getOwnPropertyDescriptor(window.HTMLMediaElement.prototype, 'src'),
    set: latePageSetter
  });
  env.firePageHide(false);
  test('pagehide 非 BFCache 清理 observer、timeout、interval 并恢复原始 hooks', () => {
    assert.equal(mutationObserver.disconnectCount, 1);
    assert.equal(performanceObserver.disconnectCount, 1);
    assert.equal(env.timeouts.size, 0);
    assert.equal(env.intervals.size, 0);
    assert.equal(window.fetch, env.nativeFetch);
    assert.equal(env.FakeXHR.prototype.open, env.nativeOpen);
    assert.equal(env.FakeXHR.prototype.send, env.nativeSend);
    assert.equal(window.Element.prototype.setAttribute, env.nativeSetAttribute);
    assert.equal(window.__m3u8grabInstalled, false);
    assert.equal(env.messages.length, 1);
  });

  test('反例：cleanup 保留页面后装 src setter，同时恢复仍由本脚本持有的 descriptor', () => {
    assert.equal(
      Object.getOwnPropertyDescriptor(window.HTMLMediaElement.prototype, 'src').set,
      latePageSetter
    );
    assert.equal(
      Object.getOwnPropertyDescriptor(window.HTMLSourceElement.prototype, 'src').set,
      env.nativeSourceSrc.set
    );
  });

  console.log(`1..${passed}`);
  console.log(`PASS: ${passed} sniffer hook integration tests`);
}

main()
  .catch(error => {
    console.error(error);
    process.exitCode = 1;
  });
