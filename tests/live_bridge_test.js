// Runs the real bridge.js (a copy, in a temp folder) against a fake agent and a
// fake game folder, and feeds it messages the way the reload transport does.
// Covers what only shows with real processes: a message over the parallel limit
// is acknowledged and reported as queued, Stop kills the running agent and lets
// the queued one in, a chat's model and effort reach the agent's command line,
// and the bridge restarts itself when its code changes while idle.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');

const ROOT = path.join(__dirname, '..');
const hex = s => Buffer.from(s, 'utf8').toString('hex');
const sleep = ms => new Promise(r => setTimeout(r, ms));
async function until(what, fn, ms = 15000) {
  const end = Date.now() + ms;
  for (;;) {
    let v;
    try { v = fn(); } catch { v = null; }
    if (v) return v;
    if (Date.now() > end) throw new Error('timed out waiting for ' + what);
    await sleep(100);
  }
}

test('queue, stop, model/effort and self-restart, end to end with a fake agent', { timeout: 90000 }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wowai-live-'));
  const bridgeDir = path.join(dir, 'bridge');
  const addons = path.join(dir, 'AddOns');
  const work = path.join(dir, 'work');
  for (const d of [bridgeDir, work, path.join(addons, 'WoWAI', 'ack'), path.join(addons, 'WoWAI', 'sig')]) fs.mkdirSync(d, { recursive: true });
  for (const f of ['bridge.js', 'agents.js', 'protocol.js']) fs.copyFileSync(path.join(ROOT, 'bridge', f), path.join(bridgeDir, f));
  fs.writeFileSync(path.join(addons, 'WoWAI', 'WoWAI.toc'), '');
  const saved = path.join(dir, 'WoWAI.lua');
  const inbox = path.join(addons, 'WoWAI', 'Inbox.lua');
  fs.writeFileSync(path.join(bridgeDir, 'config.json'), JSON.stringify({
    addonDir: addons, savedVariablesFile: saved, inboxFile: inbox, defaultCwd: work,
    slots: 5, maxParallel: 1, pollMs: 100, capture: { enabled: false }, gameContext: false, primerFile: '',
    agent: 'claude', agents: { claude: { path: path.join(__dirname, 'fixtures', 'fake_agent.js'), model: 'fable', effort: 'high' } },
  }));

  let out = '';
  let exit = null;
  const start = () => {
    exit = null;
    const p = spawn(process.execPath, [path.join(bridgeDir, 'bridge.js')], { cwd: bridgeDir, stdio: ['ignore', 'pipe', 'pipe'] });
    p.stdout.on('data', d => { out += d; });
    p.stderr.on('data', d => { out += d; });
    p.on('exit', code => { exit = code; });
    return p;
  };
  let bridge = start();
  const send = (id, chat, fields) => fs.writeFileSync(saved,
    `WoWAIDB = {\n["outbox"] = {\n["id"] = ${id},\n["session"] = "tok",\n["chat"] = "${chat}",\n${fields.join('\n')}\n},\n}\n`);
  const record = (chat, id) => {
    const src = fs.readFileSync(inbox, 'utf8');
    const m = new RegExp(`chat = "${chat}",\\s*id = ${id},\\s*status = "(\\w+)",\\s*text = "((?:[^"\\\\]|\\\\.)*)"`).exec(src);
    return m && { status: m[1], text: m[2], src };
  };
  const acked = id => fs.statSync(path.join(addons, 'WoWAI', 'ack', String(id).padStart(3, '0') + '.wav')).size > 0;

  try {
    await until('the bridge to come up', () => /Leave this window open/.test(out));
    assert.match(out, /parallel : up to 1 chats at once/);

    // A long job takes the only slot.
    send(1, 'a', [`["text"] = "${hex('long job')}",`, '["cwd"] = "",']);
    await until('job 1 to be working', () => (record('a', 1) || {}).status === 'working');
    assert.ok(acked(1));

    // A second chat is over the limit: acknowledged and shown as queued, not ignored.
    send(2, 'b', [`["text"] = "${hex('quick job')}",`, '["cwd"] = "",', '["model"] = "opus",', '["effort"] = "max",']);
    const q = await until('job 2 to be queued', () => { const r = record('b', 2); return r && r.status === 'queued' && r; });
    assert.ok(acked(2), 'a queued message is acknowledged');
    assert.match(q.text, /1 agents are running \(the limit is 1\)/);
    assert.match(q.src, /parallel = \{ max = 1, running = 1, queued = 1 \}/);
    assert.match(q.src, /v = 2,/);

    // Stop ends job 1 for real, and the queued job gets its turn with its own model and effort.
    send(3, 'a', ['["text"] = "' + hex('1') + '",', '["cwd"] = "",', '["stop"] = true,']);
    await until('job 1 to be stopped', () => /#1@tok stopped/.test(out));
    const done = await until('job 2 to finish', () => { const r = record('b', 2); return r && r.status === 'done' && r; });
    assert.match(done.text, /did quick job at effort max/);
    assert.match(done.src, /model = "fake-opus"/, 'the reply names the model the agent reported');
    assert.match(out, /stop: killing #1/);
    const transcripts = JSON.parse(fs.readFileSync(path.join(bridgeDir, 'transcripts.json'), 'utf8'));
    assert.equal(transcripts.chats.a.messages.at(-1).text, 'Stopped by the player.');
    assert.equal(transcripts.chats.b.messages.at(-1).model, 'fake-opus');

    // A chat without its own settings runs on the agent's from config.json.
    send(4, 'a', [`["text"] = "${hex('quick default')}",`, '["cwd"] = "",']);
    const def = await until('job 4 to finish', () => { const r = record('a', 4); return r && r.status === 'done' && r; });
    assert.match(def.text, /at effort high/);
    assert.match(def.src, /model = "fake-fable"/);

    // Its own code changed and nothing is running: it asks the supervisor for a restart.
    fs.appendFileSync(path.join(bridgeDir, 'protocol.js'), '\n// touched by the test\n');
    await until('the bridge to exit for a restart', () => exit !== null, 20000);
    assert.equal(exit, 75);
    assert.match(out, /protocol\.js changed and nothing is running: restarting/);

    // A file that does not parse never takes a working bridge down.
    out = '';
    bridge = start();
    await until('the bridge to come back', () => /Leave this window open/.test(out));
    fs.appendFileSync(path.join(bridgeDir, 'agents.js'), '\nthis is not javascript {{{\n');
    await until('the refusal', () => /agents\.js changed but does not load/.test(out), 20000);
    assert.equal(exit, null, 'still running the old code');
  } finally {
    try { bridge.kill(); } catch {}
    await sleep(300);
    try { fs.rmSync(dir, { recursive: true, force: true }); } catch {}
  }
});
