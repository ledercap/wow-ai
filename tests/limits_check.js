// Lua 5.1 (the game's Lua) refuses to compile a function that captures more
// than 60 upvalues or holds more than 200 locals at once. The test VM is Lua
// 5.3, which allows more, so those two limits are checked here from the syntax
// tree: an addon that crosses one loads fine in the tests and not at all in game.
'use strict';
const fs = require('fs');
const path = require('path');
const luaparse = require('luaparse');

const ADDON = process.argv[2] || path.join(__dirname, '..', 'addon', 'WoWAI');
const MAX_UPVALUES = 60;
const MAX_LOCALS = 200;

function check(file) {
  const src = fs.readFileSync(file, 'utf8');
  const ast = luaparse.parse(src, { luaVersion: '5.1', locations: true });
  const report = [];

  // One per function (the chunk is the outermost): its open scopes, the
  // variables it captured from outside, and the most locals it had at once.
  function newFn(parent, name, line) {
    return { parent, name, line, scopes: [new Map()], upvalues: new Set(), active: 0, maxActive: 0 };
  }
  function declare(fn, name) {
    fn.scopes[fn.scopes.length - 1].set(name, { name });
    fn.active++;
    if (fn.active > fn.maxActive) fn.maxActive = fn.active;
  }
  function open(fn) { fn.scopes.push(new Map()); }
  function close(fn) { fn.active -= fn.scopes.pop().size; }
  function lookup(fn, name) {
    for (let i = fn.scopes.length - 1; i >= 0; i--) {
      const d = fn.scopes[i].get(name);
      if (d) return d;
    }
    return null;
  }
  function use(fn, name) {
    if (lookup(fn, name)) return;
    const chain = [fn];
    for (let f = fn.parent; f; f = f.parent) {
      const d = lookup(f, name);
      if (d) { for (const c of chain) c.upvalues.add(d); return; }
      chain.push(f);
    }
  }
  function finish(fn) {
    report.push({ name: fn.name, line: fn.line, upvalues: fn.upvalues.size, locals: fn.maxActive });
  }

  function block(fn, body) {
    open(fn);
    for (const st of body) stmt(fn, st);
    close(fn);
  }
  function func(fn, node, name) {
    const inner = newFn(fn, name, node.loc.start.line);
    if (node.identifier && node.identifier.type === 'MemberExpression' && node.identifier.indexer === ':') declare(inner, 'self');
    for (const p of node.parameters) if (p.type === 'Identifier') declare(inner, p.name);
    for (const st of node.body) stmt(inner, st);
    finish(inner);
  }
  function nameOf(id) {
    if (!id) return '(anonymous)';
    if (id.type === 'Identifier') return id.name;
    if (id.type === 'MemberExpression') return nameOf(id.base) + id.indexer + id.identifier.name;
    return '(anonymous)';
  }
  function stmt(fn, n) {
    switch (n.type) {
      case 'LocalStatement':
        for (const e of n.init) expr(fn, e);
        for (const v of n.variables) declare(fn, v.name);
        break;
      case 'FunctionDeclaration':
        if (n.isLocal) declare(fn, n.identifier.name);
        else if (n.identifier) expr(fn, n.identifier);
        func(fn, n, nameOf(n.identifier));
        break;
      case 'AssignmentStatement':
        for (const e of n.init) expr(fn, e);
        for (const v of n.variables) expr(fn, v);
        break;
      case 'CallStatement': expr(fn, n.expression); break;
      case 'ReturnStatement': for (const e of n.arguments) expr(fn, e); break;
      case 'IfStatement':
        for (const c of n.clauses) { if (c.condition) expr(fn, c.condition); block(fn, c.body); }
        break;
      case 'WhileStatement': expr(fn, n.condition); block(fn, n.body); break;
      case 'DoStatement': block(fn, n.body); break;
      case 'RepeatStatement':
        open(fn);
        for (const st of n.body) stmt(fn, st);
        expr(fn, n.condition);
        close(fn);
        break;
      case 'ForNumericStatement':
        expr(fn, n.start); expr(fn, n.end); if (n.step) expr(fn, n.step);
        open(fn);
        for (const h of ['(for index)', '(for limit)', '(for step)']) declare(fn, h);
        declare(fn, n.variable.name);
        for (const st of n.body) stmt(fn, st);
        close(fn);
        break;
      case 'ForGenericStatement':
        for (const e of n.iterators) expr(fn, e);
        open(fn);
        for (const h of ['(for generator)', '(for state)', '(for control)']) declare(fn, h);
        for (const v of n.variables) declare(fn, v.name);
        for (const st of n.body) stmt(fn, st);
        close(fn);
        break;
      case 'BreakStatement': break;
      default: throw new Error('unhandled statement ' + n.type);
    }
  }
  function expr(fn, n) {
    if (!n) return;
    switch (n.type) {
      case 'Identifier': use(fn, n.name); break;
      case 'FunctionDeclaration': func(fn, n, '(anonymous)'); break;
      case 'MemberExpression': expr(fn, n.base); break;
      case 'IndexExpression': expr(fn, n.base); expr(fn, n.index); break;
      case 'CallExpression': expr(fn, n.base); for (const a of n.arguments) expr(fn, a); break;
      case 'TableCallExpression': expr(fn, n.base); expr(fn, n.arguments); break;
      case 'StringCallExpression': expr(fn, n.base); break;
      case 'TableConstructorExpression':
        for (const f of n.fields) {
          if (f.type === 'TableKey') expr(fn, f.key);
          expr(fn, f.value);
        }
        break;
      case 'BinaryExpression': case 'LogicalExpression': expr(fn, n.left); expr(fn, n.right); break;
      case 'UnaryExpression': expr(fn, n.argument); break;
      case 'StringLiteral': case 'NumericLiteral': case 'BooleanLiteral': case 'NilLiteral': case 'VarargLiteral': break;
      default: throw new Error('unhandled expression ' + n.type);
    }
  }

  const chunk = newFn(null, '(file)', 1);
  for (const st of ast.body) stmt(chunk, st);
  finish(chunk);
  return report;
}

let bad = 0;
for (const f of ['Codec.lua', 'WoWAI.lua', 'Inbox.lua', 'Map.lua']) {
  const report = check(path.join(ADDON, f));
  const worstUp = report.reduce((a, b) => (b.upvalues > a.upvalues ? b : a));
  const worstLoc = report.reduce((a, b) => (b.locals > a.locals ? b : a));
  console.log(`OK   ${f}: most upvalues ${worstUp.upvalues}/${MAX_UPVALUES} (${worstUp.name}, line ${worstUp.line}); most locals ${worstLoc.locals}/${MAX_LOCALS} (${worstLoc.name})`);
  for (const r of report) {
    if (r.upvalues > MAX_UPVALUES) { bad++; console.log(`TOO MANY UPVALUES: ${r.name} in ${f} at line ${r.line} captures ${r.upvalues} (Lua 5.1 allows ${MAX_UPVALUES})`); }
    if (r.locals > MAX_LOCALS) { bad++; console.log(`TOO MANY LOCALS: ${r.name} in ${f} at line ${r.line} holds ${r.locals} (Lua 5.1 allows ${MAX_LOCALS})`); }
  }
}
console.log(bad ? '>>> LIMITS FAIL' : '>>> LIMITS PASS');
process.exit(bad ? 1 : 0);
