'use strict';

// omni-p8-test LANDING-4 (2026-11-22): after seven attempts one task's replayed
// history pushed status past the client's 64 KiB cap, so neither MCP nor the CLI
// could read the session. Status now carries a summary of that history.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createAuthorityStore } = require('../lib/dual/authority-store');
const { startDaemonServer } = require('../lib/dual/daemon-server');
const { createDaemonClient } = require('../lib/dual/daemon-client');

test('status summarizes long task history instead of exceeding the 64 KiB client cap', async (t) => {
    const root = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'omni-status-history-')));
    t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    const store = createAuthorityStore(path.join(root, '.omni/runs/dual-authority'));
    store.append({ schema_version: 2, type: 'session.created', state: 'DISCOVERED', workspace_root: root,
        workspace_id: 'workspace-test', session_id: 'session-1', plan_revision: 1,
        expected_baseline: { kind: 'snapshot', id: 'a'.repeat(64) }, mode: 'auto' });
    const pad = 'x'.repeat(4000);
    const previousAttempts = Array.from({ length: 12 }, (_, i) => ({
        outcome: { attempt: i + 1, status: 'NEEDS_FIX', code: 'DUAL_CONTROLLER_REVIEW_REJECTED', summary: pad },
        handoffRejection: { attempt: i + 1, findings: [{ description: pad }] } }));
    const executions = Object.fromEntries(Array.from({ length: 12 }, (_, i) => [`lease-${i}`, { started_sequence: i, processes: { p: { note: pad } } }]));
    const real = store.derive.bind(store);
    const big = Object.assign(Object.create(Object.getPrototypeOf(store)), store, {
        derive: () => {
            const derived = real();
            derived.tasks = { 'TASK-1': { task_id: 'TASK-1', state: 'ROUTED', lastOutcome: { attempt: 13, status: 'NEEDS_FIX' }, previousAttempts, executions } };
            return derived;
        },
    });
    const daemon = await startDaemonServer({ workspaceRoot: root, authorityStore: big, orchestrator: null });
    t.after(() => daemon.close());
    const status = await createDaemonClient({ workspaceRoot: root }).status('session-1');
    const task = status.tasks['TASK-1'];
    assert.equal(task.previousAttempts, undefined);
    assert.equal(task.executions, undefined);
    assert.equal(task.execution_count, 12);
    assert.equal(task.previous_attempts.length, 12);
    assert.deepEqual(task.previous_attempts[0], { attempt: 1, status: 'NEEDS_FIX', code: 'DUAL_CONTROLLER_REVIEW_REJECTED' });
    assert.deepEqual(task.lastOutcome, { attempt: 13, status: 'NEEDS_FIX' });
});
