'use strict';

// P8 LANDING-4 (2026-11-20): a review hung silently after its fourth chunk. The
// daemon's libuv threadpool was wedged (every fs/dns request stayed queued while
// the event loop and lease renewals ran on), and the controller then blocked the
// session while the worker still held its lease, which made the attempt terminal.
// A wedged daemon now stops so its lease lapses into a classified failure, and a
// session cannot be blocked while a lease is active.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createAuthorityStore } = require('../lib/dual/authority-store');
const { startDaemonServer } = require('../lib/dual/daemon-server');
const { createDaemonClient } = require('../lib/dual/daemon-client');

function workspace(t) {
    const dir = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'omni-watchdogs-')));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    fs.writeFileSync(path.join(dir, 'index.js'), 'module.exports = 1;\n');
    fs.writeFileSync(path.join(dir, 'spec.md'), 'Return two.\n');
    return dir;
}

// An EXECUTING session with one routed isolated task (as the isolated runner tests seed it).
function seed(root) {
    const { createConfiguredSnapshotBaseline } = require('../lib/dual/snapshot-policy');
    const { writeInitialSnapshot } = require('../lib/dual/snapshot-store');
    const dir = path.join(root, '.omni/runs/dual-authority');
    const snapshot = createConfiguredSnapshotBaseline({ root }).baseline.capture();
    const store = createAuthorityStore(dir);
    store.append({ schema_version: 2, type: 'session.created', state: 'DISCOVERED', workspace_root: root,
        workspace_id: 'workspace-test', session_id: 'session-1', plan_revision: 1, expected_baseline: snapshot.identity, mode: 'auto' });
    writeInitialSnapshot({ authorityDir: dir, sessionId: 'session-1', workspaceId: 'workspace-test', workspaceRoot: root,
        identity: snapshot.identity, manifest: snapshot.manifest });
    store.append({ schema_version: 2, type: 'capability.result', from_state: 'DISCOVERED', to_state: 'CAPABILITY_SAFE',
        status: 'PASSED', checks: [{ name: 'agy_cli_and_model', status: 'PASSED' }], details: { agy_version: '1.0.0', agy_model: 'm' } });
    const task = { task_id: 'TASK-1', title: 'Task one', goal: 'Return two', owner: 'agy', risk: 'low', execution_mode: 'isolated',
        model: 'm', effort: 'high', allowed_files: ['index.js'], context_files: ['spec.md'], deny_patterns: [],
        validation_commands: [{ program: 'node', args: ['--check', 'index.js'], cwd: '.' }] };
    store.append({ schema_version: 2, type: 'plan.registered', from_state: 'INTERVIEWING', to_state: 'PLANNED',
        plan_path: 'spec.md', plan_sha256: 'b'.repeat(64), total_tasks: 1, tasks: [task] });
    store.append({ schema_version: 2, type: 'task.routed', task_id: 'TASK-1', owner: 'agy', authority_state: 'ROUTED',
        allowed_files: task.allowed_files, model: 'm', effort: 'high', reason: 'Private task' });
    return store;
}

test('session.block is refused while a task holds an active lease, and allowed once it settles', async (t) => {
    const root = workspace(t);
    const store = seed(root);
    const daemon = await startDaemonServer({ workspaceRoot: root, authorityStore: store, orchestrator: null });
    t.after(() => daemon.close());
    const client = createDaemonClient({ workspaceRoot: root });
    const lease = store.acquireLease('TASK-1', 'agy', { ttlMs: 120000 });
    await assert.rejects(client.blockSession('session-1', { reason: 'looks stuck', blocker_code: 'STALL' }),
        (error) => error.code === 'DUAL_SESSION_BLOCK_LEASE_ACTIVE' && /TASK-1/.test(error.message));
    assert.notEqual(store.derive().sessionState, 'BLOCKED');
    store.releaseLease(lease.lease_id, { reason: 'test' });
    const blocked = await client.blockSession('session-1', { reason: 'budget exhausted', blocker_code: 'BUDGET_EXHAUSTED' });
    assert.equal(blocked.session_state, 'BLOCKED');
});

test('a daemon whose fs probe never answers logs it and stops; a healthy one keeps running', async (t) => {
    const root = workspace(t);
    const store = createAuthorityStore(path.join(root, '.omni/runs/dual-authority'));
    // Only the probe's stat hangs, as every threadpool request did in the wedged daemon.
    const wedgedFs = { ...fs, promises: { ...fs.promises, stat: () => new Promise(() => {}) } };
    const wedged = [];
    const daemon = await startDaemonServer({ workspaceRoot: root, authorityStore: store, fsImpl: wedgedFs,
        ioCheckMs: 20, ioTimeoutMs: 30, onIoWedged: () => wedged.push(1) });
    t.after(() => daemon.close());
    await daemon.stopping;
    await daemon.stopped;
    assert.deepEqual([wedged.length, daemon.ioWedged()], [1, true]);

    const other = workspace(t);
    const healthy = await startDaemonServer({ workspaceRoot: other, authorityStore: createAuthorityStore(path.join(other, '.omni/runs/dual-authority')),
        ioCheckMs: 20, ioTimeoutMs: 200 });
    t.after(() => healthy.close());
    await new Promise((resolve) => setTimeout(resolve, 300));
    assert.equal(healthy.ioWedged(), false);
    assert.equal((await createDaemonClient({ workspaceRoot: other }).health()).status, 'healthy');
});
