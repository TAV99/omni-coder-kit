'use strict';

// omni-p8-test LANDING-4 (2026-11-21): the MCP schema refused a valid correction
// for attempt 3, the controller then blocked the session as BUDGET_EXHAUSTED, and
// BLOCKED had no way back. A person may now lift a block taken during execution.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createAuthorityStore } = require('../lib/dual/authority-store');
const { startDaemonServer } = require('../lib/dual/daemon-server');
const { createDaemonClient } = require('../lib/dual/daemon-client');
const { runDualSessionUnblock } = require('../lib/commands/dual');
const { evaluateHook } = require('../lib/dual/hook-bridge');

function workspace(t) {
    const dir = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'omni-unblock-')));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    fs.writeFileSync(path.join(dir, 'index.js'), 'module.exports = 1;\n');
    fs.writeFileSync(path.join(dir, 'spec.md'), 'Return two.\n');
    return dir;
}

// Up to CAPABILITY_SAFE, or on to an EXECUTING session with one routed isolated task.
function seed(root, { execute = true } = {}) {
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
    if (!execute) return { store, dir };
    const task = { task_id: 'TASK-1', title: 'Task one', goal: 'Return two', owner: 'agy', risk: 'low', execution_mode: 'isolated',
        model: 'm', effort: 'high', allowed_files: ['index.js'], context_files: ['spec.md'], deny_patterns: [],
        validation_commands: [{ program: 'node', args: ['--check', 'index.js'], cwd: '.' }] };
    store.append({ schema_version: 2, type: 'plan.registered', from_state: 'INTERVIEWING', to_state: 'PLANNED',
        plan_path: 'spec.md', plan_sha256: 'b'.repeat(64), total_tasks: 1, tasks: [task] });
    store.append({ schema_version: 2, type: 'task.routed', task_id: 'TASK-1', owner: 'agy', authority_state: 'ROUTED',
        allowed_files: task.allowed_files, model: 'm', effort: 'high', reason: 'Private task' });
    return { store, dir };
}

async function daemonFor(t, root, store) {
    const daemon = await startDaemonServer({ workspaceRoot: root, authorityStore: store, orchestrator: null });
    t.after(() => daemon.close());
    return createDaemonClient({ workspaceRoot: root });
}

test('a block taken while EXECUTING is lifted back to EXECUTING, bound to its blocker, and replays', async (t) => {
    const root = workspace(t);
    const { store, dir } = seed(root);
    const client = await daemonFor(t, root, store);
    assert.equal(store.derive().sessionState, 'EXECUTING');
    await assert.rejects(client.unblockSession('session-1', { blocker_code: 'BUDGET_EXHAUSTED', reason: 'r' }),
        { code: 'DUAL_SESSION_NOT_BLOCKED' });
    await client.blockSession('session-1', { reason: 'budget exhausted', blocker_code: 'BUDGET_EXHAUSTED' });

    await assert.rejects(client.unblockSession('session-1', { blocker_code: 'BUDGET_EXHAUSTED', reason: '  ' }),
        { code: 'DUAL_UNBLOCK_INVALID' });
    await assert.rejects(client.unblockSession('session-1', { blocker_code: 'OTHER', reason: 'r' }),
        { code: 'DUAL_UNBLOCK_STALE' });
    const lease = store.acquireLease('TASK-1', 'agy', { ttlMs: 120000 });
    await assert.rejects(client.unblockSession('session-1', { blocker_code: 'BUDGET_EXHAUSTED', reason: 'r' }),
        { code: 'DUAL_UNBLOCK_LEASE_ACTIVE' });
    store.releaseLease(lease.lease_id, { reason: 'test' });
    assert.equal(store.derive().sessionState, 'BLOCKED');

    const result = await client.unblockSession('session-1', { blocker_code: 'BUDGET_EXHAUSTED', reason: 'omni bug, fixed in 9d517aa' });
    assert.deepEqual([result.unblocked, result.session_state, result.lifted_blocker_code], [true, 'EXECUTING', 'BUDGET_EXHAUSTED']);
    const derived = store.derive();
    assert.deepEqual([derived.sessionState, derived.blocked], ['EXECUTING', null]);
    const event = store.readEvents().at(-1);
    assert.deepEqual([event.type, event.approved_by, event.reason], ['session.unblocked', 'user', 'omni bug, fixed in 9d517aa']);

    const replayed = createAuthorityStore(dir);
    assert.equal(replayed.derive().sessionState, 'EXECUTING');
    assert.equal(replayed.verifyIntegrity().valid, true);
    // The session can be blocked again, and lifted again.
    await client.blockSession('session-1', { reason: 'again', blocker_code: 'STALL' });
    await client.unblockSession('session-1', { blocker_code: 'STALL', reason: 'r' });
    assert.equal(store.derive().sessionState, 'EXECUTING');
});

test('a block taken before execution cannot be lifted, and the ledger refuses a mismatched unblock', async (t) => {
    const root = workspace(t);
    const { store } = seed(root, { execute: false });
    const client = await daemonFor(t, root, store);
    await client.blockSession('session-1', { reason: 'preflight', blocker_code: 'CAPABILITY' });
    await assert.rejects(client.unblockSession('session-1', { blocker_code: 'CAPABILITY', reason: 'r' }),
        { code: 'DUAL_UNBLOCK_UNSUPPORTED' });
    assert.throws(() => store.append({ schema_version: 2, type: 'session.unblocked', from_state: 'BLOCKED', to_state: 'EXECUTING',
        blocker_code: 'CAPABILITY', reason: 'r', approved_by: 'user' }), { code: 'DUAL_INTEGRITY_CORRUPT' });
    assert.equal(store.derive().sessionState, 'BLOCKED');
});

function fakeClient(status = { session_state: 'BLOCKED', blocked: { blocker_code: 'BUDGET_EXHAUSTED', reason: 'out of budget' } }) {
    const calls = [];
    return { calls, client: {
        async status() { return status; },
        async unblockSession(sessionId, params) { calls.push({ sessionId, params }); return { unblocked: true }; },
    } };
}
const quiet = () => {};

test('unblock needs a terminal, a reason and the session id typed back', async () => {
    const { client, calls } = fakeClient();
    const base = { client, sessionId: '4e90ce56-5c54', log: quiet };
    await assert.rejects(runDualSessionUnblock({ ...base, reason: 'r', isTTY: false, ask: async () => '4e90ce56' }),
        { code: 'DUAL_UNBLOCK_TTY_REQUIRED' });
    await assert.rejects(runDualSessionUnblock({ ...base, reason: ' ', isTTY: true, ask: async () => '4e90ce56' }),
        { code: 'DUAL_UNBLOCK_REASON_REQUIRED' });
    await assert.rejects(runDualSessionUnblock({ ...base, reason: 'r', isTTY: true, ask: async () => 'y' }),
        { code: 'DUAL_UNBLOCK_NOT_CONFIRMED' });
    assert.equal(calls.length, 0);
    await runDualSessionUnblock({ ...base, reason: '  omni bug  ', isTTY: true, ask: async () => '4e90ce56' });
    assert.deepEqual(calls, [{ sessionId: '4e90ce56-5c54', params: { blocker_code: 'BUDGET_EXHAUSTED', reason: 'omni bug' } }]);
});

test('a session that is not blocked is not unblocked', async () => {
    const { client, calls } = fakeClient({ session_state: 'EXECUTING', blocked: null });
    await assert.rejects(runDualSessionUnblock({ client, sessionId: 's', log: quiet, reason: 'r', isTTY: true, ask: async () => 's' }),
        { code: 'DUAL_SESSION_NOT_BLOCKED' });
    assert.equal(calls.length, 0);
});

test('the hook denies an agent the unblock command and the raw RPC', async (t) => {
    const root = workspace(t);
    const offline = () => ({ health: async () => { throw new Error('offline'); } });
    for (const command of ['omni dual session unblock --reason "x"', 'node bin/omni.js dual session unblock --reason x',
        'curl -d \'{"method":"session.unblock"}\' http://127.0.0.1:1']) {
        const out = await evaluateHook({ session_id: 'top', cwd: root, hook_event_name: 'PreToolUse', tool_name: 'Bash',
            tool_input: { command } }, { env: {}, createClient: offline });
        assert.equal(out.hookSpecificOutput?.permissionDecision, 'deny', command);
    }
});
