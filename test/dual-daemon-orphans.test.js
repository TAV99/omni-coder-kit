'use strict';

// P8 orphaned daemon (found 2026-11-16): a p8 daemon lived on beside its
// successor for two days. It had no lock, no discovery file and no port, so
// `omni dual daemon stop` could not reach it. A daemon that loses its lock must
// stop writing the ledger and stop; the entrypoint must exit once stopped; and
// `daemon stop` must also stop daemons of this workspace that discovery no longer names.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { acquireDaemonLock, getRuntimeDir } = require('../lib/dual/daemon-lock');
const { createAuthorityStore } = require('../lib/dual/authority-store');
const { startDaemonServer } = require('../lib/dual/daemon-server');
const { createDaemonClient } = require('../lib/dual/daemon-client');
const { listWorkspaceDaemons, stopOrphanDaemons } = require('../lib/dual/daemon-orphans');

function workspace(t) {
    const dir = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'omni-orphan-')));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    return dir;
}

const sessionCreated = (root) => ({ schema_version: 2, type: 'session.created', state: 'DISCOVERED', workspace_root: root,
    workspace_id: 'ws', session_id: 'sess-1', plan_revision: 1, expected_baseline: { kind: 'git', id: 'a'.repeat(40) }, mode: 'auto' });
const lockRecord = (pid) => `${JSON.stringify({ protocol_version: 1, workspace_id: 'x', pid, started_at: new Date().toISOString(), endpoint: null })}\n`;

test('lock: isHeld follows the file on disk', async (t) => {
    const runtimeDir = path.join(workspace(t), 'rt');
    const lock = await acquireDaemonLock({ runtimeDir, workspaceId: 'ws-1', pid: 4242 });
    assert.equal(lock.isHeld(), true);
    fs.writeFileSync(lock.lockPath, lockRecord(9999));
    assert.equal(lock.isHeld(), false, 'another daemon took it');
    fs.unlinkSync(lock.lockPath);
    assert.equal(lock.isHeld(), false, 'removed');
});

test('authority store: a write guard refuses appends, and scoped stores share it', (t) => {
    const root = workspace(t);
    const store = createAuthorityStore(path.join(root, 'authority'));
    store.setWriteGuard(() => { throw Object.assign(new Error('closed'), { code: 'DUAL_DAEMON_LOCK_LOST' }); });
    assert.throws(() => store.append(sessionCreated(root)), { code: 'DUAL_DAEMON_LOCK_LOST' });
    assert.equal(fs.existsSync(path.join(root, 'authority', 'events.ndjson')), false, 'nothing written');
    // a revision-scoped store holds the same guard: clearing it there opens the parent too
    store.forRevision('TASK-1', 'rev-1').setWriteGuard(null);
    store.append(sessionCreated(root));
    assert.equal(store.readEvents().length, 1);
});

test('daemon: losing its lock closes the ledger to it and stops it; a normal stop leaves the store usable', async (t) => {
    const root = workspace(t);
    const store = createAuthorityStore(path.join(root, '.omni', 'runs', 'dual-authority'));
    const lost = [];
    const daemon = await startDaemonServer({ workspaceRoot: root, authorityStore: store, lockCheckMs: 20, onLockLost: () => lost.push(1) });
    t.after(() => daemon.close());
    const lockPath = path.join(getRuntimeDir(root), 'daemon.lock');
    // while it holds the lock, it may write
    store.append(sessionCreated(root));
    // another daemon takes the workspace (or the runtime dir is cleaned)
    fs.writeFileSync(lockPath, lockRecord(process.pid + 1));
    await daemon.stopping;
    await daemon.stopped;
    assert.deepEqual([lost.length, daemon.lockLost()], [1, true]);
    assert.throws(() => store.append({ schema_version: 2, type: 'capability.result', from_state: 'DISCOVERED', status: 'BLOCKED',
        checks: [{ name: 'x', status: 'BLOCKED' }], to_state: 'BLOCKED' }), { code: 'DUAL_DAEMON_LOCK_LOST' });
    assert.equal(store.readEvents().length, 1);
    assert.equal(fs.readFileSync(lockPath, 'utf8').includes(String(process.pid + 1)), true, 'the other daemon\'s lock is left alone');

    const other = workspace(t);
    const otherStore = createAuthorityStore(path.join(other, '.omni', 'runs', 'dual-authority'));
    const normal = await startDaemonServer({ workspaceRoot: other, authorityStore: otherStore, lockCheckMs: 20 });
    await normal.close();
    assert.equal(normal.lockLost(), false);
    otherStore.append(sessionCreated(other));
    assert.equal(otherStore.readEvents().length, 1);
});

test('orphans: only omni daemons of this workspace are listed', () => {
    const ps = [
        '  101 /usr/local/bin/node /opt/omni/bin/omni-daemon.js --workspace /Users/me/p8',
        '  102 node /opt/omni/bin/omni-daemon.js --workspace=/Users/me/p8',
        '  103 node /opt/omni/bin/omni-daemon.js --workspace /Users/me/other',
        '  104 node /opt/omni/bin/omni.js ui --workspace /Users/me/p8',
        '  105 node /opt/omni dir/bin/omni-daemon.js --workspace /Users/me/my project',
        '  200 node /opt/omni/bin/omni-daemon.js --workspace /Users/me/p8',
    ].join('\n');
    const list = listWorkspaceDaemons(['/Users/me/p8', '/Users/me/my project'], { exec: () => ps, platform: 'darwin', selfPid: 200 });
    assert.deepEqual(list.map((d) => d.pid), [101, 102, 105]);
    assert.deepEqual(listWorkspaceDaemons(['/x'], { exec: () => ps, platform: 'win32' }), []);
    assert.deepEqual(listWorkspaceDaemons(['/x'], { exec: () => { throw new Error('no ps'); }, platform: 'linux' }), []);
});

test('orphans: SIGTERM first, SIGKILL when it stays, the just-stopped daemon is left to exit on its own', async () => {
    const alive = new Set([11, 12, 13]);
    const signals = [];
    const kill = (pid, signal) => {
        signals.push([pid, signal]);
        if (pid === 14) throw Object.assign(new Error('gone'), { code: 'ESRCH' });
        if (pid === 11 || signal === 'SIGKILL') alive.delete(pid);
    };
    const results = await stopOrphanDaemons(['/p8'], { list: () => [{ pid: 11 }, { pid: 12 }, { pid: 13 }, { pid: 14 }], exclude: [13, null],
        kill, isAlive: (pid) => alive.has(pid), sleep: async () => {}, graceMs: 0 });
    assert.deepEqual(results, [{ pid: 11, signal: 'SIGTERM', exited: true }, { pid: 12, signal: 'SIGKILL', exited: true },
        { pid: 14, signal: null, exited: true }]);
    assert.deepEqual(signals, [[11, 'SIGTERM'], [12, 'SIGTERM'], [12, 'SIGKILL'], [14, 'SIGTERM']]);
    assert.equal(alive.has(13), true);
});

// The real entrypoint: it exits after a stop, and on its own once its lock is gone.
function startEntrypoint(root) {
    const child = spawn(process.execPath, [path.join(__dirname, '..', 'bin', 'omni-daemon.js'), '--workspace', root],
        { cwd: root, stdio: 'ignore', env: { ...process.env, OMNI_DUAL_LOCK_CHECK_MS: '50' } });
    const exited = new Promise((resolve) => child.on('exit', (code) => resolve(code)));
    return { child, exited };
}
const within = (promise, ms, what) => Promise.race([promise,
    new Promise((_, reject) => { const t = setTimeout(() => reject(new Error(`${what} within ${ms}ms`)), ms); t.unref(); })]);

test('entrypoint: exits after daemon stop, and exits by itself when its lock disappears', async (t) => {
    const root = workspace(t);
    const first = startEntrypoint(root);
    t.after(() => first.child.kill('SIGKILL'));
    const client = createDaemonClient({ workspaceRoot: root });
    await client.waitForHealthy({ timeoutMs: 20_000, intervalMs: 50 });
    await client.stop();
    assert.equal(await within(first.exited, 20_000, 'exit after stop'), 0);

    const second = startEntrypoint(root);
    t.after(() => second.child.kill('SIGKILL'));
    await client.waitForHealthy({ timeoutMs: 20_000, intervalMs: 50 });
    // the 2026-11-16 shape: the runtime files vanish under a live daemon
    fs.rmSync(getRuntimeDir(root), { recursive: true, force: true });
    assert.equal(await within(second.exited, 20_000, 'exit after lock loss'), 0);
});
