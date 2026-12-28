'use strict';

const assert = require('node:assert/strict');
const path = require('node:path');

// 直接测试 App 打包使用的同一份脚本；Node 环境不会安装浏览器 hooks。
const detection = require(path.join(__dirname, '../Sources/App/Resources/injected.js'));
const { canonicalizeURL, detect, mergeDetections, parseContentDisposition } = detection;

let passed = 0;
function test(name, body) {
  try {
    body();
    passed += 1;
    console.log(`ok ${passed} - ${name}`);
  } catch (error) {
    console.error(`not ok ${passed + 1} - ${name}`);
    throw error;
  }
}

test('canonical URL 统一 host、默认端口和 fragment，并保留签名 query', () => {
  assert.equal(
    canonicalizeURL('HTTPS://Media.Example:443/a/../v/master.m3u8?token=b&sig=a#part'),
    'https://media.example/v/master.m3u8?token=b&sig=a'
  );
  assert.equal(
    canonicalizeURL('/manifest', 'https://media.example/player?id=7'),
    'https://media.example/manifest'
  );
  assert.equal(
    canonicalizeURL('http://Media.Example:80/video.mp4?b=2&a=1'),
    'http://media.example/video.mp4?b=2&a=1'
  );
  assert.equal(canonicalizeURL('https://media.example'), 'https://media.example/');
  assert.equal(
    canonicalizeURL('https://media.example/a/../v?token=a'),
    canonicalizeURL('https://media.example/v?token=a')
  );
});

test('URL 后缀识别 HLS / DASH / 视频 / 音频 / 字幕', () => {
  assert.deepEqual(
    [detect('https://e.test/master.M3U8?x=1').kind, detect('https://e.test/master.M3U8?x=1').category],
    ['hls', 'manifest']
  );
  assert.equal(detect('https://e.test/manifest.mpd').kind, 'dash');
  assert.deepEqual(
    [detect('https://e.test/movie.mp4').kind, detect('https://e.test/movie.mp4').category],
    ['file', 'video']
  );
  assert.equal(detect('https://e.test/audio.aac').category, 'audio');
  assert.equal(detect('https://e.test/captions.vtt').category, 'subtitle');
});

test('无后缀 URL 可由 Content-Type 识别 HLS 与 DASH', () => {
  const hls = detect('https://e.test/api/load?id=42', {
    contentType: 'application/vnd.apple.mpegurl; charset=utf-8'
  });
  assert.equal(hls.kind, 'hls');
  assert.equal(hls.category, 'manifest');
  assert.equal(hls.contentType, 'application/vnd.apple.mpegurl');

  const dash = detect('https://e.test/api/load?id=43', { contentType: 'application/dash+xml' });
  assert.equal(dash.kind, 'dash');
  assert.equal(dash.category, 'manifest');
});

test('无后缀 URL 可由响应 MIME 识别媒体与字幕', () => {
  assert.equal(detect('https://e.test/blob-endpoint', { contentType: 'video/mp4' }).category, 'video');
  assert.equal(detect('https://e.test/audio-endpoint', { contentType: 'audio/mpeg' }).category, 'audio');
  assert.equal(detect('https://e.test/subtitle-endpoint', { contentType: 'text/vtt' }).category, 'subtitle');
});

test('text/plain 无后缀响应通过 #EXTM3U / #EXT-X- 内容签名识别 HLS', () => {
  const result = detect('https://e.test/play', {
    contentType: 'text/plain',
    body: '\uFEFF  \n#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:4.0,\nseg.ts'
  });
  assert.equal(result.kind, 'hls');
  assert.equal(result.category, 'manifest');

  const tagsOnly = detect('https://e.test/play-tags', {
    contentType: 'application/octet-stream',
    body: '#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,'
  });
  assert.equal(tagsOnly.kind, 'hls');

  const withoutMIME = detect('https://e.test/no-content-type', {
    body: '#EXTM3U  \n#EXT-X-VERSION:3'
  });
  assert.equal(withoutMIME.kind, 'hls');
});

test('XML / namespace MPD 内容签名识别无后缀 DASH，HTML 不误报', () => {
  const result = detect('https://e.test/watch', {
    contentType: 'text/xml',
    body: '<?xml version="1.0"?><!-- cached --><MPD xmlns="urn:mpeg:dash:schema:mpd:2011"></MPD>'
  });
  assert.equal(result.kind, 'dash');

  const namespaced = detect('https://e.test/watch-ns', {
    body: '<?xml version="1.0"?><dash:MPD type="static"></dash:MPD>'
  });
  assert.equal(namespaced.kind, 'dash');

  assert.equal(detect('https://e.test/article', {
    contentType: 'text/html',
    body: '<html><body>&lt;MPD&gt;</body></html>'
  }), null);
});

test('Content-Disposition 提供文件名与清单类型，长度和 Range 元数据保留', () => {
  const result = detect('https://e.test/download', {
    contentType: 'application/octet-stream',
    contentDisposition: "attachment; filename*=UTF-8''master%20list.m3u8",
    contentLength: '18432',
    acceptRanges: 'Bytes'
  });
  assert.equal(result.kind, 'hls');
  assert.equal(result.fileName, 'master list.m3u8');
  assert.equal(result.contentLength, 18432);
  assert.equal(result.acceptRanges, 'bytes');
  assert.equal(parseContentDisposition('attachment; filename="movie.mp4"'), 'movie.mp4');
});

test('内容签名与 MIME 强证据可修正误导性的 URL 后缀', () => {
  const signed = detect('https://e.test/not-video.mp4', {
    contentType: 'text/plain',
    body: '#EXTM3U\n#EXT-X-VERSION:3'
  });
  assert.equal(signed.kind, 'hls');

  const mime = detect('https://e.test/not-video.mp4', { contentType: 'application/x-mpegURL' });
  assert.equal(mime.kind, 'hls');
});

test('canonical 去重合并保留旧字段并接收新元数据', () => {
  const first = detect('HTTPS://Media.Example:443/v/master?token=a#first', {
    contentType: 'text/plain',
    body: '#EXTM3U\n#EXT-X-VERSION:3',
    source: 'fetch-request'
  });
  const second = detect('https://media.example/v/master?token=a#second', {
    contentLength: 4096,
    contentDisposition: 'attachment; filename="master.m3u8"',
    source: 'fetch-response'
  });
  assert.equal(first.url, second.url);
  const merged = mergeDetections(first, second);
  assert.equal(merged.kind, 'hls');
  assert.equal(merged.contentType, 'text/plain');
  assert.equal(merged.contentLength, 4096);
  assert.equal(merged.fileName, 'master.m3u8');
  assert.equal(merged.source, 'fetch-response');
});

test('低置信度重复事件不降级已确认清单，页面元数据仍可更新', () => {
  const confirmed = detect('https://e.test/movie.mp4', {
    contentType: 'application/vnd.apple.mpegurl',
    contentLength: 100
  });
  const duplicate = detect('https://e.test/movie.mp4', { source: 'dom' });
  duplicate.pageTitle = '新页面标题';
  const merged = mergeDetections(confirmed, duplicate);
  assert.equal(merged.kind, 'hls');
  assert.equal(merged.category, 'manifest');
  assert.equal(merged.contentType, 'application/vnd.apple.mpegurl');
  assert.equal(merged.contentLength, 100);
  assert.equal(merged.pageTitle, '新页面标题');
  assert.equal(merged.source, 'dom');
});

test('反例：类型 loser 不得覆盖 category/contentType，winner 也不继承不相容 MIME', () => {
  const confirmed = detect('https://e.test/movie.mp4', {
    contentType: 'application/vnd.apple.mpegurl',
    contentLength: 100,
    body: '#EXTM3U\n#EXT-X-VERSION:3'
  });
  const conflicting = detect('https://e.test/movie.mp4', {
    contentType: 'video/mp4',
    contentLength: 200
  });
  const retained = mergeDetections(confirmed, conflicting);
  assert.equal(retained.kind, 'hls');
  assert.equal(retained.category, 'manifest');
  assert.equal(retained.contentType, 'application/vnd.apple.mpegurl');
  assert.equal(retained.contentLength, 200, '非类型元数据仍应更新');

  const oldVideo = detect('https://e.test/movie.mp4', { contentType: 'video/mp4' });
  const confirmedHLS = detect('https://e.test/movie.mp4', { body: '#EXTM3U\n#EXT-X-VERSION:3' });
  const upgraded = mergeDetections(oldVideo, confirmedHLS);
  assert.equal(upgraded.kind, 'hls');
  assert.equal(upgraded.category, 'manifest');
  assert.equal(upgraded.contentType, undefined, 'HLS winner 不得保留旧 video/mp4');
});

test('重复合并不会用空值擦除已有元数据', () => {
  const oldValue = detect('https://e.test/file.mp4', {
    contentType: 'video/mp4',
    contentLength: 999,
    fileName: undefined
  });
  const newValue = detect('https://e.test/file.mp4', {
    contentType: '',
    contentLength: undefined
  });
  const merged = mergeDetections(oldValue, newValue);
  assert.equal(merged.contentType, 'video/mp4');
  assert.equal(merged.contentLength, 999);
});

test('无效协议、空输入、坏 URL 与无法判定的资源被忽略', () => {
  const invalid = [
    '', '   ', 'blob:https://e.test/00000000-0000-0000-0000-000000000000',
    'data:application/vnd.apple.mpegurl;base64,I0VYVE0zVQ==',
    'ftp://e.test/master.m3u8', 'not a url'
  ];
  for (const value of invalid) {
    assert.equal(canonicalizeURL(value), null, value);
    assert.equal(detect(value), null, value);
  }
  assert.equal(detect('https://e.test/api/unknown'), null);
  assert.equal(detect('https://e.test/file.mp4', { contentLength: '-2' }).contentLength, undefined);
});

console.log(`1..${passed}`);
console.log(`PASS: ${passed} sniffer detection regression tests`);
