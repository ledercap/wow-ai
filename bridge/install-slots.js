#!/usr/bin/env node
'use strict';
// Creates the reply-slot addons and signal files that the no-reload transport needs.
// WoW only indexes addon folders and files at launch, so run this once, then restart
// the game. Safe to re-run: existing files are left alone.

const fs = require('fs');
const path = require('path');

const cfg = JSON.parse(fs.readFileSync(path.join(__dirname, 'config.json'), 'utf8'));
const addons = cfg.addonDir;
const N = cfg.slots || 200;
const ACT = cfg.actMax || 60;
const PRESENCE = cfg.presenceMax || 2000;
const iface = cfg.tocInterface || '16001';

if (!fs.existsSync(path.join(addons, 'WoWAI', 'WoWAI.toc'))) {
  console.error('WoWAI addon not found under ' + addons);
  process.exit(1);
}

let made = 0, kept = 0, updated = 0;
function ensure(file, content) {
  if (fs.existsSync(file)) { kept++; return; }
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, content);
  made++;
}
// For files this script owns outright (the slot .toc): bring an older one up to date.
function sync(file, content) {
  if (!fs.existsSync(file)) return ensure(file, content);
  if (fs.readFileSync(file, 'utf8') === content) { kept++; return; }
  fs.writeFileSync(file, content);
  updated++;
}

for (let i = 1; i <= N; i++) {
  const name = 'WoWAI_S' + String(i).padStart(3, '0');
  const dir = path.join(addons, name);
  // Group puts all the slots under the one "WoW AI" row of the addon list
  // (collapsed by default) instead of 200 rows of their own; the grey title
  // marks them as plumbing where a client shows them anyway.
  sync(path.join(dir, name + '.toc'), [
    '## Interface: ' + iface,
    '## Title: |cff808080WoW AI reply slot ' + String(i).padStart(3, '0') + '|r',
    '## Notes: Mailbox for one reply from the WoW AI bridge (the game can only read a file once per session, so each reply needs a fresh one). Load-on-demand: costs nothing until used. Leave it enabled.',
    '## Group: WoWAI',
    '## Category: Chat',
    '## LoadOnDemand: 1',
    '## Dependencies: WoWAI',
    '',
    'Inbox.lua',
    '',
  ].join('\n'));
  ensure(path.join(dir, 'Inbox.lua'), 'WoWAI_SlotData = nil\n');
  ensure(path.join(addons, 'WoWAI', 'sig', String(i).padStart(3, '0') + '.wav'), '');
  ensure(path.join(addons, 'WoWAI', 'ack', String(i).padStart(3, '0') + '.wav'), '');
  // Heartbeat files: one per agent action, flipped valid by the bridge as it works.
  for (let k = 1; k <= ACT; k++) {
    ensure(path.join(addons, 'WoWAI', 'act', String(i).padStart(3, '0'), String(k).padStart(2, '0') + '.wav'), '');
  }
}

// Presence files: the bridge flips one every 30 s so the game can show "connected".
for (let k = 1; k <= PRESENCE; k++) {
  ensure(path.join(addons, 'WoWAI', 'presence', String(k).padStart(4, '0') + '.wav'), '');
}

// Control files for the addon's self-test: one always empty, one always valid.
ensure(path.join(addons, 'WoWAI', 'ctl', 'empty.wav'), '');
ensure(path.join(addons, 'WoWAI', 'ctl', 'valid.wav'), require('./protocol').SILENT_WAV);

console.log(`slots: ${N}  files created: ${made}  updated: ${updated}  already present: ${kept}`);
if (made > 0 || updated > 0) console.log('Now fully quit and relaunch WoW so it sees the new files.');
