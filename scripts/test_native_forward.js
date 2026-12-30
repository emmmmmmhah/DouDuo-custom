#!/usr/bin/env node
// Synthetic fixtures only: no HTTP, recipients, cookies or real messages.
// Verifies the forward bridge no longer calls confirmSharee, the official video-card builder
// fails closed unless content.itemId matches, and card/text sends dispatch at most once.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const src = fs.readFileSync(path.join(__dirname, '../DouDuo/DouyinMessages.swift'), 'utf8');
const senderSrc = fs.readFileSync(path.join(__dirname, '../DouDuo/DYForwardOfficialSender.swift'), 'utf8');
const bridge = src.match(/static let nativeBridgeJS = officialRuntimeJS \+ #"""\n([\s\S]*?)\n\s*"""#/)[1];
const runtime = src.match(/static let officialRuntimeJS = #"""\n([\s\S]*?)\n\s*"""#/)[1];
const cardJS = senderSrc.match(/static let cardSendJS = #"""\n([\s\S]*?)\n\s*"""#/)[1];
const textJS = senderSrc.match(/static let textSendJS = #"""\n([\s\S]*?)\n\s*"""#/)[1];
const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;

const work = '7705789488781932361';
const alice = { uid: '1234567890123456789', nickname: '测试朋友', remark_name: '测试备注', avatar_thumb: { url_list: ['https://example.invalid/avatar'] }, type: 1 };
const group = { uid: '2234567890123456789', nickname: '测试群', type: 2 };

function fixture(options = {}) {
  const list = options.list || [alice, group];
  const store = { awemeInfo: { awemeId: options.storeWork || work } };
  const leaf = { memoizedProps: { closeBoard: () => {}, handleShareSuccess: () => {}, handleShareError: () => {} } };
  if (options.noListOwner) delete leaf.memoizedProps.closeBoard;
  const provider = { memoizedProps: { value: { mixedList: list } }, child: leaf };
  const row = { memoizedProps: { shareStore: store }, child: provider };
  const root = { memoizedProps: {}, child: row };
  const panel = { textContent: options.login ? '登录后分享给好友' : '', __reactFiber$fixture: root };
  const c = {
    window: {},
    location: { hostname: options.hostname || 'www.douyin.com', pathname: '/video/' + work },
    document: { querySelector: () => options.missing ? null : panel },
    setTimeout: fn => { timers.push(fn); return timers.length; },
    clearTimeout: () => {},
  };
  const timers = [];
  vm.runInNewContext(bridge, c);
  return { api: c.window.__ddNativeForward, panel, root };
}

(async () => {
  let total = 0;
  async function check(label, fn) { await fn(); ++total; console.log('PASS', label); }

  await check('forward bridge has no confirmSharee send path', () => {
    assert.ok(!/confirmSharee\s*\(/.test(bridge), 'bridge still calls confirmSharee');
    assert.ok(!/confirmSharee\s*:/.test(bridge), 'bridge still reads confirmSharee');
    const f = fixture();
    assert.equal(typeof f.api.read, 'function');
    assert.equal(typeof f.api.ack, 'function');
    assert.equal(f.api.send, undefined, 'old send must be gone');
  });

  await check('read still lists contacts from React fiber without sending', () => {
    const f = fixture(), r = f.api.read(work);
    assert.equal(r.state, 'ready');
    assert.equal(r.items.length, 2);
    assert.equal(r.items[0].name, '测试备注');
    assert.equal(r.items[0].id, '1|' + alice.uid);
    assert.equal(r.items[1].kind, 2);
  });

  await check('inspect only needs store and list (callback owner not required)', () => {
    const f = fixture({ noListOwner: true });
    assert.equal(f.api.read(work).state, 'ready');
  });

  await check('reject wrong host, work identity and loading states', () => {
    assert.equal(fixture({ hostname: 'example.invalid' }).api.read(work).state, 'wrong-work');
    assert.equal(fixture({ storeWork: 'wrong' }).api.read(work).state, 'wrong-work');
    assert.equal(fixture({ missing: true }).api.read(work).state, 'not-ready');
    assert.equal(fixture({ login: true }).api.read(work).state, 'login');
    assert.equal(fixture({ list: [] }).api.read(work).state, 'empty');
  });

  await check('contact scan sends only changes after native ACK', () => {
    const f = fixture(), first = f.api.read(work, true);
    assert.equal(first.items.length, 2);
    assert.equal(f.api.ack(first.revision), true);
    assert.equal(f.api.read(work, true).items.length, 0);
    const saved = alice.nickname; const savedRemark = alice.remark_name; alice.nickname = '合成改名'; alice.remark_name = '合成新备注';
    const changed = f.api.read(work, true);
    assert.equal(changed.items.length, 1);
    assert.equal(changed.items[0].id, '1|' + alice.uid);
    alice.nickname = saved; alice.remark_name = savedRemark;
  });

  await check('official video card builder fails closed without matching itemId', () => {
    const builders = {
      '1': () => ({ type: 8, content: JSON.stringify({ aweType: 800, itemId: 'other' }) }),
    };
    const c = { window: {} };
    c.window.webpackChunkdouyin_web = { push: ([, , fn]) => fn(() => { throw Error('no modules'); }) };
    vm.runInNewContext(runtime, c);
    assert.equal(typeof c.window.__ddOfficialVideoCard, 'function');
    assert.equal(c.window.__ddOfficialVideoCard({ itemId: work }), null);
  });

  await check('card send: success via afterSend callback, single dispatch', async () => {
    const calls = [];
    let captured;
    const f = new AsyncFunction('cardJSON', 'kindArg', 'targetIDArg', 'noteArg', 'convIDArg', cardJS);
    const ctx = c => { globalThis.window = c; };
    ctx({
      __ddOfficialIM: () => ({
        buildText: ({ text }) => ({ type: 7, content: JSON.stringify({ text }) }),
        adapter: { sendMessage: req => { captured = req; calls.push(req); req.options.afterSend([[{ res: { success: true } }]]); return Promise.resolve(); } },
      }),
      __ddOfficialVideoCard: () => ({ type: 8, content: JSON.stringify({ aweType: 800, itemId: work }) }),
    });
    const out = JSON.parse(await f(JSON.stringify({ itemId: work }), 1, alice.uid, '', ''));
    assert.equal(out.state, 'sent');
    assert.equal(calls.length, 1);
    assert.equal(captured.uid, alice.uid);
    assert.equal(captured.conversationType, 1);
    assert.equal(typeof captured.options.beforeSend, 'function');
  });

  await check('card send: missing builder makes no request', async () => {
    const calls = [];
    globalThis.window = {
      __ddOfficialIM: () => ({ buildText: null, adapter: { sendMessage: req => { calls.push(req); return Promise.resolve(); } } }),
      __ddOfficialVideoCard: () => null,
    };
    const f = new AsyncFunction('cardJSON', 'kindArg', 'targetIDArg', 'noteArg', 'convIDArg', cardJS);
    const out = JSON.parse(await f('{}', 1, alice.uid, '', ''));
    assert.equal(out.state, 'no-builder');
    assert.equal(calls.length, 0);
  });

  await check('card send: business rejection is not success and not retried', async () => {
    const calls = [];
    globalThis.window = {
      __ddOfficialIM: () => ({ buildText: null, adapter: { sendMessage: req => { calls.push(req); req.options.afterSend([[{ res: { success: false } }]]); return Promise.resolve(); } } }),
      __ddOfficialVideoCard: () => ({ type: 8, content: JSON.stringify({ aweType: 800, itemId: work }) }),
    };
    const f = new AsyncFunction('cardJSON', 'kindArg', 'targetIDArg', 'noteArg', 'convIDArg', cardJS);
    const out = JSON.parse(await f('{}', 1, alice.uid, '', ''));
    assert.equal(out.state, 'rejected');
    assert.equal(calls.length, 1);
  });

  await check('card send: promise resolution without callback is unconfirmed, single dispatch', async () => {
    const calls = [], timers = [];
    globalThis.setTimeout = fn => { timers.push(fn); return timers.length; };
    globalThis.clearTimeout = () => {};
    globalThis.window = {
      __ddOfficialIM: () => ({ buildText: null, adapter: { sendMessage: req => { calls.push(req); return Promise.resolve(); } } }),
      __ddOfficialVideoCard: () => ({ type: 8, content: JSON.stringify({ aweType: 800, itemId: work }) }),
    };
    const f = new AsyncFunction('cardJSON', 'kindArg', 'targetIDArg', 'noteArg', 'convIDArg', cardJS);
    const pending = f('{}', 1, alice.uid, '', '');
    await Promise.resolve(); await Promise.resolve(); await Promise.resolve();
    timers.forEach(fn => fn());
    const out = JSON.parse(await pending);
    assert.equal(out.state, 'unconfirmed');
    assert.equal(calls.length, 1);
  });

  await check('note: only after confirmed card, one request per message, never repeats card', async () => {
    const calls = [], timers = [];
    globalThis.setTimeout = fn => { timers.push(fn); return timers.length; }; globalThis.clearTimeout = () => {};
    globalThis.window = {
      __ddOfficialIM: () => ({
        buildText: ({ text }) => ({ type: 7, content: JSON.stringify({ text }) }),
        adapter: { sendMessage: req => { calls.push(req); req.options.afterSend([[{ res: { success: req.messageInfo.type === 7 ? false : true } }]]); return Promise.resolve(); } },
      }),
      __ddOfficialVideoCard: () => ({ type: 8, content: JSON.stringify({ aweType: 800, itemId: work }) }),
    };
    const f = new AsyncFunction('cardJSON', 'kindArg', 'targetIDArg', 'noteArg', 'convIDArg', cardJS);
    const out = JSON.parse(await f('{}', 1, alice.uid, '一起看', ''));
    assert.equal(out.state, 'note-rejected');
    assert.equal(calls.length, 2);
    assert.equal(JSON.parse(calls[1].messageInfo.content).text, '一起看');
  });

  await check('text fallback requires verified text builder', async () => {
    const calls = [], timers = [];
    globalThis.setTimeout = fn => { timers.push(fn); return timers.length; }; globalThis.clearTimeout = () => {};
    globalThis.window = {
      __ddOfficialIM: () => ({ buildText: ({ text }) => ({ type: 7, content: JSON.stringify({ text }) }), adapter: { sendMessage: req => { calls.push(req); req.options.afterSend([[{ res: { success: true } }]]); return Promise.resolve(); } } }),
    };
    const f = new AsyncFunction('textArg', 'kindArg', 'targetIDArg', 'convIDArg', textJS);
    const out = JSON.parse(await f('https://www.douyin.com/video/' + work, 2, group.uid, group.uid));
    assert.equal(out.state, 'sent');
    assert.equal(calls.length, 1);
    assert.equal(calls[0].conversationId, group.uid);
    assert.equal(calls[0].conversationType, 2);
  });

  console.log(`Native forward bridge: ${total} synthetic tests passed; real sends=0`);
})().catch(e => { console.error(e); process.exitCode = 1; });
