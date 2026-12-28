// M3U8 Grab — 唯一注入实现，同时导出纯检测函数供 Node 回归使用。
// 运行期采用事件驱动 + 小批量回传；blob:/data: 不会被包装成可下载资源。
(function (root) {
  'use strict';

  var MAX_BODY_PREFIX = 65536;
  var MAX_FULL_TEXT = 4000000;

  function stringValue(value, limit) {
    if (value === undefined || value === null) { return undefined; }
    var text;
    try { text = String(value).trim(); } catch (e) { return undefined; }
    if (!text) { return undefined; }
    return text.slice(0, limit || 2048);
  }

  function canonicalizeURL(raw, baseURL) {
    var text = stringValue(raw, 16384);
    if (!text || /^(?:blob|data):/i.test(text)) { return null; }
    try {
      var base = baseURL || (root && root.location ? root.location.href : undefined);
      var parsed = new URL(text, base);
      if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') { return null; }
      if (!parsed.hostname) { return null; }
      // fragment 不参与 HTTP 请求；保留全部 query（包括签名参数），避免错误合并签名 URL。
      parsed.hash = '';
      return parsed.href;
    } catch (e) {
      return null;
    }
  }

  function normalizeMIME(value) {
    var text = stringValue(value, 255);
    return text ? text.split(';')[0].trim().toLowerCase() : undefined;
  }

  function parseContentDisposition(value) {
    var text = stringValue(value, 4096);
    if (!text) { return undefined; }
    var name;
    var extended = /(?:^|;)\s*filename\*\s*=\s*(?:UTF-8'')?([^;]+)/i.exec(text);
    if (extended) {
      name = extended[1].trim().replace(/^"|"$/g, '');
      try { name = decodeURIComponent(name); } catch (e) { /* 保留原值 */ }
    } else {
      var regular = /(?:^|;)\s*filename\s*=\s*("(?:[^"\\]|\\.)*"|[^;]*)/i.exec(text);
      if (regular) {
        name = regular[1].trim();
        if (name.charAt(0) === '"') {
          name = name.slice(1, -1).replace(/\\(["\\])/g, '$1');
        }
      }
    }
    name = stringValue(name, 1024);
    if (!name) { return undefined; }
    name = name.replace(/^.*[\\/]/, '').replace(/[\u0000-\u001f\u007f]/g, '').trim();
    return name || undefined;
  }

  function byExtension(name) {
    var text = stringValue(name, 4096);
    if (!text) { return null; }
    var path = text.split(/[?#]/)[0];
    var match = /\.([a-z0-9]{1,10})$/i.exec(path);
    if (!match) { return null; }
    var ext = match[1].toLowerCase();
    if (ext === 'm3u8' || ext === 'm3u') { return { kind: 'hls', category: 'manifest' }; }
    if (ext === 'mpd') { return { kind: 'dash', category: 'manifest' }; }
    if (/^(?:mp4|m4v|mov|ts|m2ts|mts|flv|mkv|webm|avi|3gp)$/.test(ext)) {
      return { kind: 'file', category: 'video' };
    }
    if (/^(?:mp3|m4a|aac|ogg|oga|wav|opus|flac)$/.test(ext)) {
      return { kind: 'file', category: 'audio' };
    }
    if (/^(?:vtt|srt|ass|ssa|ttml|dfxp)$/.test(ext)) {
      return { kind: 'file', category: 'subtitle' };
    }
    return null;
  }

  function byMIME(value) {
    var mime = normalizeMIME(value);
    if (!mime) { return null; }
    if (mime.indexOf('mpegurl') !== -1) { return { kind: 'hls', category: 'manifest' }; }
    if (mime === 'application/dash+xml') { return { kind: 'dash', category: 'manifest' }; }
    if (mime === 'text/vtt' || mime === 'application/x-subrip' || mime === 'text/srt'
        || mime === 'application/ttml+xml' || mime === 'application/x-ass') {
      return { kind: 'file', category: 'subtitle' };
    }
    if (mime.indexOf('video/') === 0) { return { kind: 'file', category: 'video' }; }
    if (mime.indexOf('audio/') === 0) { return { kind: 'file', category: 'audio' }; }
    return null;
  }

  function byContent(text) {
    if (typeof text !== 'string' || !text) { return null; }
    var prefix = text.slice(0, MAX_BODY_PREFIX);
    var left = prefix.replace(/^\uFEFF/, '').replace(/^\s+/, '');
    if (/^#EXTM3U[ \t]*(?:\r?\n|$)/.test(left) || /(?:^|\r?\n)#EXT-X-[A-Z0-9-]+/i.test(prefix)) {
      return { kind: 'hls', category: 'manifest' };
    }
    // XML 声明、注释和 namespace 可以位于 MPD 前面；排除普通 HTML 中的字符串误报。
    if (!/<html[\s>]/i.test(prefix) && /<(?:[A-Za-z0-9_-]+:)?MPD(?:\s[^>]*)?\/?\s*>/i.test(prefix)) {
      return { kind: 'dash', category: 'manifest' };
    }
    return null;
  }

  function contentLengthValue(value) {
    if (value === undefined || value === null || value === '') { return undefined; }
    var number = Number(value);
    if (!isFinite(number) || number < 0 || number > Number.MAX_SAFE_INTEGER) { return undefined; }
    return Math.floor(number);
  }

  /// details 可包含 baseURL/contentType/contentLength/contentDisposition/acceptRanges/body/hintKind/hintCategory。
  function detect(rawURL, details) {
    details = details || {};
    var url = canonicalizeURL(rawURL, details.baseURL);
    if (!url) { return null; }

    var contentType = normalizeMIME(details.contentType);
    var contentDisposition = stringValue(details.contentDisposition, 4096);
    var fileName = parseContentDisposition(contentDisposition);
    var path = '';
    try { path = new URL(url).pathname; } catch (e) { return null; }

    var candidate = byContent(details.body);
    var confidence = 100;
    if (!candidate && contentType) { candidate = byMIME(contentType); confidence = 80; }
    if (!candidate && fileName) { candidate = byExtension(fileName); confidence = 70; }
    if (!candidate) { candidate = byExtension(path); confidence = 60; }
    if (!candidate && details.hintKind) {
      var hint = String(details.hintKind).toLowerCase();
      if (hint === 'hls' || hint === 'dash' || hint === 'file') {
        var hintCategory = stringValue(details.hintCategory, 32);
        candidate = {
          kind: hint,
          category: hint === 'file' ? (hintCategory || 'file') : 'manifest'
        };
        confidence = 20;
      }
    }
    if (!candidate) { return null; }

    var result = {
      url: url,
      kind: candidate.kind,
      category: candidate.kind === 'file' ? (candidate.category || 'file') : 'manifest',
      confidence: confidence
    };
    if (contentType) { result.contentType = contentType; }
    var length = contentLengthValue(details.contentLength);
    if (length !== undefined) { result.contentLength = length; }
    if (contentDisposition) { result.contentDisposition = contentDisposition; }
    if (fileName) { result.fileName = fileName; }
    var ranges = stringValue(details.acceptRanges, 64);
    if (ranges) { result.acceptRanges = ranges.toLowerCase(); }
    var source = stringValue(details.source, 64);
    if (source) { result.source = source; }
    return result;
  }

  var MERGE_FIELDS = [
    'contentLength', 'contentDisposition', 'fileName', 'acceptRanges',
    'source', 'pageURL', 'pageTitle'
  ];
  var RECORD_COMPARE_FIELDS = ['url', 'kind', 'category', 'confidence', 'contentType'].concat(MERGE_FIELDS);

  /// 同一 canonical URL 的新旧检测合并：强证据决定类型，新非空元数据不会因重复事件丢失。
  function mergeDetections(previous, incoming) {
    if (!previous) { return incoming; }
    if (!incoming) { return previous; }
    if (previous.url !== incoming.url) { return incoming; }

    var previousConfidence = previous.confidence || 0;
    var incomingConfidence = incoming.confidence || 0;
    var incomingWins = incomingConfidence >= previousConfidence
      || (previous.kind === 'file' && incoming.kind !== 'file');
    var winner = incomingWins ? incoming : previous;
    var merged = {};
    var key;

    for (key in previous) {
      if (Object.prototype.hasOwnProperty.call(previous, key)) { merged[key] = previous[key]; }
    }
    for (var i = 0; i < MERGE_FIELDS.length; i++) {
      key = MERGE_FIELDS[i];
      if (incoming[key] !== undefined && incoming[key] !== null && incoming[key] !== '') {
        merged[key] = incoming[key];
      }
    }
    merged.kind = winner.kind;
    merged.category = winner.category || (winner.kind === 'file' ? 'file' : 'manifest');
    // category/contentType 与 kind 是同一判定，不能由未获胜的重复响应覆盖。
    if (incomingWins && incoming.contentType !== undefined && incoming.contentType !== null
        && incoming.contentType !== '') {
      merged.contentType = incoming.contentType;
    } else if (incomingWins && (previous.kind !== merged.kind || previous.category !== merged.category)) {
      // 类型已升级/改变而 winner 未提供 MIME，旧 MIME 不再相容，不能继承。
      delete merged.contentType;
    }
    merged.confidence = Math.max(previousConfidence, incomingConfidence);
    return merged;
  }

  var api = {
    canonicalizeURL: canonicalizeURL,
    normalizeMIME: normalizeMIME,
    parseContentDisposition: parseContentDisposition,
    detect: detect,
    mergeDetections: mergeDetections
  };
  // Node 只加载纯函数，不构造 window、不安装 hooks。
  if (!root && typeof module !== 'undefined' && module.exports) { module.exports = api; }
  if (!root || !root.document || !root.location) { return; }

  var window = root;
  if (window.__m3u8grabInstalled) { return; }
  window.__m3u8grabInstalled = true;

  var HANDLER = 'm3u8grab';
  var MAX_RECORDS = 1500;
  var MAX_ACTIVE_READS = 8;
  var MAX_MUTATION_NODES = 300;
  var BATCH_SIZE = 48;
  var registry = new Map();
  var pending = new Map();
  var flushTimer = null;
  var fallbackTimer = null;
  var observer = null;
  var performanceObserver = null;
  var activeReads = 0;
  var stopped = false;
  var performanceCursor = 0;

  function handlerAvailable() {
    return !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[HANDLER]);
  }

  function payloadFor(record) {
    var fields = [
      'url', 'kind', 'category', 'contentType', 'contentLength', 'contentDisposition',
      'fileName', 'acceptRanges', 'source', 'pageURL', 'pageTitle'
    ];
    var payload = {};
    for (var i = 0; i < fields.length; i++) {
      var key = fields[i];
      if (record[key] !== undefined) { payload[key] = record[key]; }
    }
    return payload;
  }

  function recordsEqual(a, b) {
    if (!a || !b) { return false; }
    for (var i = 0; i < RECORD_COMPARE_FIELDS.length; i++) {
      var key = RECORD_COMPARE_FIELDS[i];
      if (a[key] !== b[key]) { return false; }
    }
    return true;
  }

  function scheduleFlush(delay) {
    if (stopped || flushTimer !== null || pending.size === 0 || !handlerAvailable()) { return; }
    flushTimer = setTimeout(flush, delay === undefined ? 100 : delay);
  }

  function flush() {
    if (flushTimer !== null) { clearTimeout(flushTimer); flushTimer = null; }
    if (stopped || pending.size === 0 || !handlerAvailable()) { return; }
    var batch = [];
    var keys = [];
    var iterator = pending.entries();
    var next = iterator.next();
    while (!next.done && batch.length < BATCH_SIZE) {
      keys.push(next.value[0]);
      batch.push(payloadFor(next.value[1]));
      next = iterator.next();
    }
    try {
      window.webkit.messageHandlers[HANDLER].postMessage({ type: 'batch', version: 2, streams: batch });
      for (var i = 0; i < keys.length; i++) { pending.delete(keys[i]); }
    } catch (e) {
      return; // 保留 pending，下一次事件会重试，且不覆盖已合并元数据。
    }
    if (pending.size) { scheduleFlush(20); }
  }

  function enqueue(record) {
    if (stopped) { return; }
    pending.delete(record.url);
    pending.set(record.url, record);
    if (pending.size >= BATCH_SIZE) { flush(); }
    else { scheduleFlush(); }
  }

  function report(raw, hintKind, details) {
    if (stopped) { return null; }
    details = details || {};
    details.hintKind = hintKind || details.hintKind;
    var detected = detect(raw, details);
    if (!detected) { return null; }
    detected.pageURL = window.location.href;
    detected.pageTitle = stringValue(document.title, 1024) || '';

    var previous = registry.get(detected.url);
    var merged = mergeDetections(previous, detected);
    if (recordsEqual(previous, merged)) { return merged; }

    registry.delete(merged.url);
    registry.set(merged.url, merged);
    while (registry.size > MAX_RECORDS) {
      var oldest = registry.keys().next();
      if (oldest.done) { break; }
      registry.delete(oldest.value);
      pending.delete(oldest.value);
    }
    enqueue(merged);
    return merged;
  }

  // ---------- 响应头与有界内容签名 ----------

  function responseMetadata(response, source) {
    var headers = response && response.headers;
    function get(name) {
      try { return headers && headers.get ? (headers.get(name) || undefined) : undefined; }
      catch (e) { return undefined; }
    }
    return {
      contentType: get('content-type'),
      contentLength: get('content-length'),
      contentDisposition: get('content-disposition'),
      acceptRanges: get('accept-ranges'),
      source: source
    };
  }

  function shouldReadBody(response, detected) {
    if (!response || typeof response.clone !== 'function') { return false; }
    var mime = normalizeMIME(responseMetadata(response).contentType) || '';
    var textual = mime.indexOf('text/') === 0 || /mpegurl|dash\+xml|xml|json|octet-stream/.test(mime);
    var manifest = detected && detected.category === 'manifest';
    var unknownWithoutMIME = !mime && !detected;
    if (!textual && !manifest && !unknownWithoutMIME) { return false; }
    var length = contentLengthValue(responseMetadata(response).contentLength);
    if (length !== undefined && length > MAX_FULL_TEXT && !manifest && mime === 'application/octet-stream') {
      return false;
    }
    return true;
  }

  function scanText(text) {
    if (!text) { return; }
    var re = /https?:\/\/[^\s"'\\<>()]+?\.(?:m3u8|m3u|mpd)(?:[?#][^\s"'\\<>()]*)?/gi;
    var match;
    var count = 0;
    while ((match = re.exec(text)) !== null && count < 100) {
      report(match[0], null, { source: 'content' });
      count += 1;
    }
  }

  function consumeText(text, url, metadata) {
    if (stopped || !text) { return; }
    var prefix = text.slice(0, MAX_BODY_PREFIX);
    var details = {};
    for (var key in metadata) {
      if (Object.prototype.hasOwnProperty.call(metadata, key)) { details[key] = metadata[key]; }
    }
    details.body = prefix;
    report(url, null, details);
    scanText(prefix);
  }

  function inspectResponseBody(response, url, metadata) {
    if (stopped || activeReads >= MAX_ACTIVE_READS) { return; }
    activeReads += 1;
    var completed = false;

    function finish(text) {
      if (completed) { return; }
      completed = true;
      activeReads -= 1;
      if (text) { consumeText(text, url, metadata); }
    }

    try {
      var clone = response.clone();
      if (clone.body && clone.body.getReader && typeof TextDecoder === 'function') {
        var reader = clone.body.getReader();
        var chunks = [];
        var total = 0;

        function decodeChunks() {
          try {
            var bytes = new Uint8Array(total);
            var offset = 0;
            for (var i = 0; i < chunks.length; i++) {
              bytes.set(chunks[i], offset);
              offset += chunks[i].length;
            }
            finish(new TextDecoder('utf-8').decode(bytes));
          } catch (e) { finish(); }
        }

        function pump() {
          reader.read().then(function (result) {
            if (stopped) { finish(); return; }
            if (result.value && result.value.length) {
              var remaining = MAX_BODY_PREFIX - total;
              var chunk = result.value.length > remaining ? result.value.slice(0, remaining) : result.value;
              chunks.push(chunk);
              total += chunk.length;
            }
            if (result.done || total >= MAX_BODY_PREFIX) {
              if (!result.done) {
                try {
                  var cancellation = reader.cancel();
                  if (cancellation && cancellation.catch) { cancellation.catch(function () {}); }
                } catch (e) { /* 忽略 */ }
              }
              decodeChunks();
            } else {
              pump();
            }
          }, function () { finish(); });
        }
        pump();
      } else {
        var length = contentLengthValue(metadata.contentLength);
        if (length !== undefined && length > MAX_FULL_TEXT) { finish(); return; }
        clone.text().then(function (text) { finish(text.slice(0, MAX_BODY_PREFIX)); }, function () { finish(); });
      }
    } catch (e) {
      finish();
    }
  }

  function handleResponse(response, fallbackURL, source) {
    if (!response) { return; }
    var url = response.url || fallbackURL;
    if (!url) { return; }
    var metadata = responseMetadata(response, source);
    var detected = report(url, null, metadata);
    if (shouldReadBody(response, detected)) { inspectResponseBody(response, url, metadata); }
  }

  // ---------- fetch / XHR ----------
  var nativeFetch = window.fetch;
  var wrappedFetch = null;
  if (typeof nativeFetch === 'function') {
    wrappedFetch = function (input) {
      var url = null;
      try {
        if (typeof input === 'string') { url = input; }
        else if (input && input.url) { url = input.url; }
      } catch (e) { /* 忽略 */ }
      if (url) { report(url, null, { source: 'fetch-request' }); }

      var promise = nativeFetch.apply(this, arguments);
      try {
        promise.then(function (response) {
          try { handleResponse(response, url, 'fetch-response'); } catch (e) { /* 忽略 */ }
        }, function () {});
      } catch (e) { /* 忽略 */ }
      return promise;
    };
    window.fetch = wrappedFetch;
  }

  var XHR = window.XMLHttpRequest;
  var nativeOpen = XHR && XHR.prototype ? XHR.prototype.open : null;
  var nativeSend = XHR && XHR.prototype ? XHR.prototype.send : null;
  var wrappedOpen = null;
  var wrappedSend = null;
  if (XHR && XHR.prototype && nativeOpen && nativeSend) {
    wrappedOpen = function (method, url) {
      try {
        this.__m3u8grabURL = url;
        report(url, null, { source: 'xhr-request' });
      } catch (e) { /* 忽略 */ }
      return nativeOpen.apply(this, arguments);
    };
    XHR.prototype.open = wrappedOpen;

    wrappedSend = function () {
      var self = this;
      try {
        self.addEventListener('load', function () {
          try {
            var url = self.responseURL || self.__m3u8grabURL;
            var metadata = {
              contentType: self.getResponseHeader('content-type') || undefined,
              contentLength: self.getResponseHeader('content-length') || undefined,
              contentDisposition: self.getResponseHeader('content-disposition') || undefined,
              acceptRanges: self.getResponseHeader('accept-ranges') || undefined,
              source: 'xhr-response'
            };
            var detected = report(url, null, metadata);
            var text = null;
            if (self.responseType === '' || self.responseType === 'text') {
              if (typeof self.responseText === 'string') { text = self.responseText; }
            }
            if (text && shouldReadBody({ clone: function () {}, headers: { get: function (name) {
              if (name === 'content-type') { return metadata.contentType; }
              if (name === 'content-length') { return metadata.contentLength; }
              return null;
            } } }, detected)) {
              consumeText(text, url, metadata);
            }
          } catch (e) { /* 忽略 */ }
        }, { once: true });
      } catch (e) { /* 忽略 */ }
      return nativeSend.apply(this, arguments);
    };
    XHR.prototype.send = wrappedSend;
  }

  // ---------- media/src/setAttribute 与增量 MutationObserver ----------
  function inspectElement(element) {
    if (!element || !element.getAttribute) { return; }
    var tag = (element.tagName || '').toLowerCase();
    var type = null;
    try { type = element.getAttribute('type'); } catch (e) { /* 忽略 */ }
    var hintKind = tag === 'track' ? 'file' : null;
    var hintCategory = tag === 'track' ? 'subtitle' : (tag === 'audio' ? 'audio' : (tag === 'video' ? 'video' : null));
    var details = { contentType: type, source: 'dom', hintCategory: hintCategory };
    var attributes = ['src', 'data-src', 'data-url', 'data-video', 'href'];
    for (var i = 0; i < attributes.length; i++) {
      var value = null;
      try { value = element.getAttribute(attributes[i]); } catch (e) { /* 忽略 */ }
      if (value) { report(value, hintKind, details); }
    }
    try {
      if (element.currentSrc) { report(element.currentSrc, hintKind, details); }
    } catch (e) { /* 忽略 */ }
  }

  var patchedDescriptors = [];
  function hookSource(proto) {
    if (!proto) { return; }
    try {
      var descriptor = Object.getOwnPropertyDescriptor(proto, 'src');
      if (!descriptor || !descriptor.set || !descriptor.configurable) { return; }
      var wrappedSetter = function (value) {
        try { report(value, null, { source: 'media-src' }); } catch (e) { /* 忽略 */ }
        return descriptor.set.call(this, value);
      };
      Object.defineProperty(proto, 'src', {
        configurable: true,
        enumerable: descriptor.enumerable,
        get: descriptor.get,
        set: wrappedSetter
      });
      patchedDescriptors.push({ proto: proto, descriptor: descriptor, wrappedSetter: wrappedSetter });
    } catch (e) { /* 忽略 */ }
  }
  hookSource(window.HTMLMediaElement && window.HTMLMediaElement.prototype);
  hookSource(window.HTMLSourceElement && window.HTMLSourceElement.prototype);

  var nativeSetAttribute = window.Element && window.Element.prototype ? window.Element.prototype.setAttribute : null;
  var wrappedSetAttribute = null;
  if (nativeSetAttribute) {
    wrappedSetAttribute = function (name) {
      var result = nativeSetAttribute.apply(this, arguments);
      try {
        var lower = typeof name === 'string' ? name.toLowerCase() : '';
        if (lower === 'src' || lower === 'data-src' || lower === 'href'
            || lower === 'data-url' || lower === 'data-video' || lower === 'type') {
          inspectElement(this);
        }
      } catch (e) { /* 忽略 */ }
      return result;
    };
    window.Element.prototype.setAttribute = wrappedSetAttribute;
  }

  var MEDIA_SELECTOR = 'video,audio,source,track,a[href],link[href],[data-url],[data-video]';
  function scanMedia() {
    if (stopped || !document.querySelectorAll) { return; }
    try {
      var nodes = document.querySelectorAll(MEDIA_SELECTOR);
      var limit = Math.min(nodes.length, 500);
      for (var i = 0; i < limit; i++) { inspectElement(nodes[i]); }
    } catch (e) { /* 忽略 */ }
  }

  function scanAddedNode(node, budget) {
    if (!node || node.nodeType !== 1 || budget.count >= MAX_MUTATION_NODES) { return; }
    budget.count += 1;
    inspectElement(node);
    if (!node.querySelectorAll) { return; }
    try {
      var inner = node.querySelectorAll(MEDIA_SELECTOR);
      var limit = Math.min(inner.length, MAX_MUTATION_NODES - budget.count);
      for (var i = 0; i < limit; i++) {
        budget.count += 1;
        inspectElement(inner[i]);
      }
    } catch (e) { /* 忽略 */ }
  }

  try {
    observer = new MutationObserver(function (records) {
      if (stopped) { return; }
      var budget = { count: 0 };
      for (var i = 0; i < records.length && budget.count < MAX_MUTATION_NODES; i++) {
        var record = records[i];
        if (record.type === 'attributes') {
          budget.count += 1;
          inspectElement(record.target);
        } else {
          var added = record.addedNodes;
          for (var j = 0; j < added.length && budget.count < MAX_MUTATION_NODES; j++) {
            scanAddedNode(added[j], budget);
          }
        }
      }
    });
    observer.observe(document.documentElement || document, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ['src', 'data-src', 'data-url', 'data-video', 'href', 'type']
    });
  } catch (e) { /* 忽略 */ }

  // ---------- PerformanceObserver + 低频有界 fallback ----------
  function reportPerformanceEntry(entry) {
    if (entry && entry.name) { report(entry.name, null, { source: 'performance' }); }
  }
  try {
    if (typeof PerformanceObserver === 'function') {
      performanceObserver = new PerformanceObserver(function (list) {
        var entries = list.getEntries();
        for (var i = 0; i < entries.length; i++) { reportPerformanceEntry(entries[i]); }
      });
      performanceObserver.observe({ type: 'resource', buffered: true });
    }
  } catch (e) {
    try {
      if (performanceObserver) { performanceObserver.observe({ entryTypes: ['resource'] }); }
    } catch (ignored) { performanceObserver = null; }
  }

  function scanPerformance() {
    try {
      var entries = performance.getEntriesByType('resource') || [];
      if (performanceCursor > entries.length) { performanceCursor = 0; }
      var end = Math.min(entries.length, performanceCursor + 200);
      for (var i = performanceCursor; i < end; i++) { reportPerformanceEntry(entries[i]); }
      performanceCursor = end;
    } catch (e) { /* 忽略 */ }
  }

  function onDOMReady() {
    scanMedia();
    scanPerformance();
  }
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', onDOMReady, { once: true });
  } else {
    onDOMReady();
  }

  // 不再每 1.2 秒扫全 DOM/全 performance；15 秒增量检查，5 分钟后停止。
  var fallbackTicks = 0;
  fallbackTimer = setInterval(function () {
    fallbackTicks += 1;
    scanPerformance();
    if (fallbackTicks % 4 === 0) { scanMedia(); }
    if (fallbackTicks >= 20) { clearInterval(fallbackTimer); fallbackTimer = null; }
  }, 15000);

  function cleanup() {
    if (stopped) { return; }
    stopped = true;
    if (flushTimer !== null) { clearTimeout(flushTimer); flushTimer = null; }
    if (fallbackTimer !== null) { clearInterval(fallbackTimer); fallbackTimer = null; }
    if (observer) { observer.disconnect(); observer = null; }
    if (performanceObserver) { performanceObserver.disconnect(); performanceObserver = null; }
    pending.clear();
    registry.clear();
    if (wrappedFetch && window.fetch === wrappedFetch) { window.fetch = nativeFetch; }
    if (wrappedOpen && XHR.prototype.open === wrappedOpen) { XHR.prototype.open = nativeOpen; }
    if (wrappedSend && XHR.prototype.send === wrappedSend) { XHR.prototype.send = nativeSend; }
    if (wrappedSetAttribute && window.Element.prototype.setAttribute === wrappedSetAttribute) {
      window.Element.prototype.setAttribute = nativeSetAttribute;
    }
    for (var i = 0; i < patchedDescriptors.length; i++) {
      try {
        var patch = patchedDescriptors[i];
        var current = Object.getOwnPropertyDescriptor(patch.proto, 'src');
        // 页面可能在我们之后安装自己的 setter；只恢复仍由本脚本持有的 descriptor。
        if (current && current.set === patch.wrappedSetter) {
          Object.defineProperty(patch.proto, 'src', patch.descriptor);
        }
      } catch (e) { /* 忽略 */ }
    }
    window.__m3u8grabInstalled = false;
  }

  window.addEventListener('pagehide', function (event) {
    flush();
    // BFCache 页面返回时仍保留 hooks；真正离开才释放本页观察器、队列和定时器。
    if (!event.persisted) { cleanup(); }
  });
  document.addEventListener('visibilitychange', function () {
    if (document.visibilityState === 'hidden') { flush(); }
  });
})(typeof window !== 'undefined' ? window : null);
