'use strict';

const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const { spawnSync } = require('node:child_process');

const root = path.resolve(__dirname, '..');
const environment = '.agents/cache/graphify-venv';
const installed = fs.existsSync(path.join(root, environment, 'bin/graphify'));

test('project Graphify keeps tracked docs, links RPC consumers and rejects stale graphs', {
  skip: installed ? false : 'Run scripts/graphify setup for the offline indexing test',
}, (t) => {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-index-'));
  t.after(() => fs.rmSync(cwd, { recursive: true, force: true }));
  function run(command, ...args) {
    return spawnSync(command, args, { cwd, encoding: 'utf8', timeout: 45000 });
  }
  function ok(command, ...args) {
    const result = run(command, ...args);
    assert.equal(result.status, 0, result.stderr);
    return result.stdout;
  }
  function put(file, content) {
    fs.mkdirSync(path.dirname(path.join(cwd, file)), { recursive: true });
    fs.writeFileSync(path.join(cwd, file), content);
  }
  ok('git', 'init', '-q', '--template=');
  put('.gitignore', 'docs/\n');
  put('docs/guide.md', '# Recovery contract\nUse v1.recover.\n');
  put('native/src/service.rs', 'rpc_methods! { Recover => "v1.recover" }\n');
  put('native/src/bin/core.rs', 'fn start() { call("recover", params); }\n');
  put('native/tests/e2e/fixture.rs', 'fn test() { f.rpc("recover", params); }\n');
  put('apps/Example.swift', 'let method = "v1.recover"\n');
  put('.env', 'TEST=private\n');
  ok('git', 'add', '-f', 'docs', 'native', 'apps', '.env');
  put('untracked.js', 'function unrelated() {}\n');
  fs.mkdirSync(path.join(cwd, 'scripts'));
  for (const file of ['scripts/graphify', 'scripts/graphify_index.py']) {
    fs.copyFileSync(path.join(root, file), path.join(cwd, file));
  }
  fs.mkdirSync(path.join(cwd, '.agents/cache'), { recursive: true });
  fs.symlinkSync(path.join(root, environment), path.join(cwd, environment), 'dir');
  const cli = 'scripts/graphify';
  ok(cli, 'build');
  const rpc = ok(cli, 'explain', 'v1.recover');
  for (const file of ['service.rs', 'guide.md', 'core.rs', 'fixture.rs', 'Example.swift']) {
    assert.ok(rpc.includes(file), rpc);
  }
  const index = JSON.parse(fs.readFileSync(path.join(cwd, 'graphify-out/index.json')));
  assert.ok(!('.env' in index.inputs || 'untracked.js' in index.inputs));
  put('docs/guide.md', '# Revised\n');
  assert.equal(run(cli, 'check').status, 1);
  assert.equal(run(cli, 'explain', 'v1.recover').status, 1);
  ok(cli, 'build');
  assert.doesNotMatch(ok(cli, 'explain', 'v1.recover'), /guide\.md/);
  put('graphify-out/graph.json', '{}');
  assert.equal(run(cli, 'check').status, 1);
});
