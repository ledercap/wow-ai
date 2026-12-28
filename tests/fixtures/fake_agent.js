#!/usr/bin/env node
'use strict';
// A stand-in for the Claude CLI (tests/live_bridge_test.js): reads the prompt on
// stdin, says which model and effort it was started with, then either answers
// at once ("quick ...") or keeps working until it is killed.
const args = process.argv.slice(2);
const flag = name => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : ''; };
let prompt = '';
process.stdin.on('data', d => { prompt += d; });
process.stdin.on('end', () => {
  const say = o => process.stdout.write(JSON.stringify(o) + '\n');
  say({ type: 'system', subtype: 'init', session_id: 'sess-' + process.pid, model: 'fake-' + (flag('--model') || 'default') });
  say({ type: 'assistant', message: { content: [{ type: 'text', text: 'working on: ' + prompt.trim() }] } });
  if (/^quick/.test(prompt.trim())) {
    say({ type: 'result', result: `did ${prompt.trim()} at effort ${flag('--effort') || 'none'}\n\nTL;DR:\ndone`, is_error: false });
    process.exit(0);
  }
  setInterval(() => {}, 1000); // a long job: only Stop ends it
});
