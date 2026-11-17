'use strict';

// SPEC-UI-MODELS §4 (M3): change a role's model or effort at any time; it applies
// at the role's next safe point and never under a running turn.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const http = require('node:http');
const { createBindingChangeStore, applyToBinding } = require('../lib/squad/binding-changes');
const { createBindingChangeApplier } = require('../lib/dual/binding-change-apply');
const { createOrchestratorSwitch } = require('../lib/ui/orchestrator-switch');
const { transcriptTurnState } = require('../lib/squad/runtimes/transcript');

function project(t, { reviewer = true } = {}) {
    const root = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'omni-binding-change-')));
    t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    fs.mkdirSync(path.join(root, '.omni', 'squad'), { recursive: true });
    fs.writeFileSync(path.join(root, '.omni', 'manifest.json'), JSON.stringify({ version: '3.2.0', ide: 'squad',
        workerRuntime: 'claude', workerModel: 'sonnet', workerEffort: 'low', orchestratorRuntime: 'codex' }));
    fs.writeFileSync(path.join(root, '.omni', 'squad.local.json'), JSON.stringify({ schema_version: 1, preset: 'squad',
        roles: { orchestrator: { runtime: 'codex', model: 'gpt-6.1-sol', effort: 'high' },
            worker: [{ id: 'worker-1', runtime: 'claude', model: 'sonnet', effort: 'low' }],
            reviewer: reviewer ? { runtime: 'codex', model: 'gpt-6.1-sol', effort: 'high' } : null },
        probed: {}, updated_at: '2026-11-17T00:00:00.000Z' }));
    return root;
}
const binding = (root) => JSON.parse(fs.readFileSync(path.join(root, '.omni', 'squad.local.json'), 'utf8'));
const manifest = (root) => JSON.parse(fs.readFileSync(path.join(root, '.omni', 'manifest.json'), 'utf8'));

const CATALOG = {
    codex: { ok: true, source: 'app-server', models: [{ id: 'gpt-6.1-sol', efforts: ['low', 'medium', 'high'] }, { id: 'gpt-6-astra', efforts: ['high', 'xhigh'] }] },
    claude: { ok: true, source: 'list_models', fullIdPrefix: 'claude-', models: [{ id: 'sonnet', efforts: ['low', 'high'] }, { id: 'opus', efforts: ['low', 'high', 'max'] }] },
};
const catalog = async (runtime) => CATALOG[runtime];

test('request: only models the CLI lists, efforts the model takes, a bound role and a real change', async (t) => {
    const root = project(t);
    const store = createBindingChangeStore({ root });
    await assert.rejects(store.request({ role: 'worker-7', model: 'opus', catalog }), { code: 'BINDING_CHANGE_UNKNOWN_ROLE' });
    await assert.rejects(store.request({ role: 'bogus', model: 'opus', catalog }), { code: 'BINDING_CHANGE_INVALID' });
    await assert.rejects(store.request({ role: 'worker-1', model: 'gpt-6-astra', catalog }), { code: 'BINDING_CHANGE_MODEL_UNKNOWN' });
    await assert.rejects(store.request({ role: 'orchestrator', model: 'gpt-6-astra', effort: 'low', catalog }), { code: 'BINDING_CHANGE_EFFORT_UNKNOWN' });
    await assert.rejects(store.request({ role: 'worker-1', model: 'sonnet', effort: 'low', catalog }), { code: 'BINDING_CHANGE_NOOP' });
    await assert.rejects(store.request({ role: 'worker-1', model: 'opus' }), { code: 'BINDING_CHANGE_NO_CATALOG' });
    // a full claude id beyond the alias list is accepted (fullIdPrefix)
    const full = await store.request({ role: 'worker-1', model: 'claude-opus-5-5', catalog });
    const newer = await store.request({ role: 'worker-1', model: 'opus', effort: 'max', reason: 'harder task', catalog });
    assert.deepEqual(store.list().map((c) => c.status), ['superseded', 'pending']);
    assert.equal(store.list()[0].change_id, full.change_id);
    assert.deepEqual([newer.from, newer.to, newer.runtime, newer.reason], [{ model: 'sonnet', effort: 'low' }, { model: 'opus', effort: 'max' }, 'claude', 'harder task']);
    assert.equal(store.pendingFor('worker-1').change_id, newer.change_id);
    assert.equal(binding(root).roles.worker[0].model, 'sonnet', 'a request never touches the binding');
    await store.cancel(newer.change_id);
    assert.equal(store.pendingFor('worker-1'), null);
    assert.equal(await store.settle(newer.change_id, { status: 'applied' }), null, 'a cancelled change cannot apply');
    await assert.rejects(store.cancel(newer.change_id), { code: 'BINDING_CHANGE_SETTLED' });
    assert.equal(fs.statSync(store.file).mode & 0o777, 0o600);
});

test('applyToBinding moves the slot and the legacy manifest fields the dual engine reads', (t) => {
    const root = project(t);
    applyToBinding(root, { role: 'worker-1', runtime: 'claude', to: { model: 'opus', effort: 'max' } });
    assert.deepEqual(binding(root).roles.worker[0], { id: 'worker-1', runtime: 'claude', model: 'opus', effort: 'max' });
    assert.deepEqual([manifest(root).workerModel, manifest(root).workerEffort], ['opus', 'max']);
    applyToBinding(root, { role: 'reviewer', runtime: 'codex', to: { model: 'gpt-6-astra' } });
    assert.deepEqual(binding(root).roles.reviewer, { runtime: 'codex', model: 'gpt-6-astra' });
    assert.throws(() => applyToBinding(root, { role: 'reviewer', runtime: 'claude', to: { model: 'opus' } }), { code: 'BINDING_CHANGE_STALE' });
});

function fakeAuthority({ tasks = { T1: { owner: 'agy', state: 'ROUTED' } }, leases = {} } = {}) {
    const events = [];
    return { events, derive: () => ({ tasks, leases, capability: { status: 'PASSED', details: { agy_model: 'sonnet', agy_version: '2.1.322' } } }),
        append(event) { events.push(event); } };
}

test('worker: waits while any attempt of that worker runs; a failed reprobe keeps the old model', async (t) => {
    const root = project(t);
    const store = createBindingChangeStore({ root });
    await store.request({ role: 'worker-1', model: 'opus', effort: 'high', catalog });
    const busy = fakeAuthority({ tasks: { T1: { owner: 'agy' }, T2: { owner: 'agy' } }, leases: { L: { status: 'active', task_id: 'T2' } } });
    const probes = [];
    const applier = createBindingChangeApplier({ workspaceRoot: root, store, probe: async (a) => { probes.push(a); return { ok: false, reason: 'claude 2.1.322 does not list model opus' }; } });
    assert.equal((await applier.beforeWorkerAttempt({ authorityStore: busy, taskId: 'T1' })).reason, 'worker_busy');
    assert.deepEqual([probes.length, store.pendingFor('worker-1')?.status], [0, 'pending']);
    const idle = fakeAuthority();
    assert.equal((await applier.beforeWorkerAttempt({ authorityStore: idle, taskId: 'T1' })).status, 'failed');
    assert.deepEqual([idle.events.length, binding(root).roles.worker[0].model], [0, 'sonnet']);
    assert.match(store.list().at(-1).error, /does not list model opus/);
    assert.equal(await applier.beforeWorkerAttempt({ authorityStore: idle, taskId: 'T1' }), null, 'nothing pending any more');
});

test('worker: a refused ledger append puts the binding back', async (t) => {
    const root = project(t);
    const store = createBindingChangeStore({ root });
    await store.request({ role: 'worker-1', model: 'opus', effort: 'high', catalog });
    const authority = { ...fakeAuthority(), append() { throw new Error('integrity'); } };
    const applier = createBindingChangeApplier({ workspaceRoot: root, store,
        probe: async (a) => ({ ok: true, capability: { runtime: 'claude', version: '2.1.322', model: a.model } }) });
    assert.equal((await applier.beforeWorkerAttempt({ authorityStore: authority, taskId: 'T1' })).status, 'failed');
    assert.deepEqual([binding(root).roles.worker[0].model, binding(root).roles.worker[0].effort, manifest(root).workerModel], ['sonnet', 'low', 'sonnet']);
});

test('reviewer: applies at the next review and is recorded for that task', async (t) => {
    const root = project(t);
    const store = createBindingChangeStore({ root });
    const applier = createBindingChangeApplier({ workspaceRoot: root, store });
    const authority = fakeAuthority();
    assert.equal(await applier.beforeReview({ authorityStore: authority, taskId: 'T1' }), null);
    await store.request({ role: 'reviewer', model: 'gpt-6-astra', effort: 'xhigh', catalog });
    assert.equal(binding(root).roles.reviewer.model, 'gpt-6.1-sol');
    assert.equal((await applier.beforeReview({ authorityStore: authority, taskId: 'T1' })).status, 'applied');
    assert.deepEqual([binding(root).roles.reviewer.model, binding(root).roles.reviewer.effort], ['gpt-6-astra', 'xhigh']);
    assert.deepEqual([authority.events[0].type, authority.events[0].role, authority.events[0].task_id], ['binding.change.applied', 'reviewer', 'T1']);
    assert.deepEqual(store.list().at(-1).applied_to, { review_of: 'T1' });
});

function fakeHost({ status = 'running', sessionId = null, restartError = null } = {}) {
    const host = { restarts: [], recorded: [], current: status,
        status: () => ({ status: host.current }),
        sessionRef: () => ({ runtime: 'codex', session_id: sessionId }),
        recordSession: (runtime, id) => host.recorded.push([runtime, id]),
        async restart(opts) { host.restarts.push({ ...opts, model: binding(host.root).roles.orchestrator.model }); if (restartError && host.restarts.length === 1) throw restartError; } };
    return host;
}

test('orchestrator: waits for the turn, then restarts on the new model and resumes the conversation', async (t) => {
    const root = project(t);
    const store = createBindingChangeStore({ root });
    await store.request({ role: 'orchestrator', model: 'gpt-6-astra', effort: 'xhigh', catalog });
    const host = Object.assign(fakeHost({ sessionId: null }), { root });
    let turn = 'running';
    let located = { runtime: 'codex', file: '/x', sessionId: '019a0000-0000-7000-8000-000000000001' };
    const sw = createOrchestratorSwitch({ projectRoot: root, host, store, transcript: { locate: () => located }, turnState: () => turn });
    assert.equal((await sw.tick()).reason, 'turn_running');
    assert.equal(binding(root).roles.orchestrator.model, 'gpt-6.1-sol', 'nothing moves mid-turn');
    turn = 'idle';
    located = { ...located, sessionId: null };
    assert.equal((await sw.tick()).reason, 'no_resume', 'no new conversation without the user');
    located = { ...located, sessionId: '019a0000-0000-7000-8000-000000000001' };
    assert.equal((await sw.tick()).status, 'applied');
    assert.deepEqual(host.restarts, [{ resume: true, model: 'gpt-6-astra' }]);
    assert.deepEqual(host.recorded, [['codex', '019a0000-0000-7000-8000-000000000001']]);
    assert.deepEqual(store.list().at(-1).applied_to, { resumed_session: '019a0000-0000-7000-8000-000000000001' });
    assert.equal(await sw.tick(), null);
});

test('orchestrator: stopped takes the model at its next start; a failed restart goes back to the old model', async (t) => {
    const root = project(t);
    const store = createBindingChangeStore({ root });
    await store.request({ role: 'orchestrator', model: 'gpt-6-astra', effort: 'high', catalog });
    const stopped = Object.assign(fakeHost({ status: 'exited' }), { root });
    const sw = createOrchestratorSwitch({ projectRoot: root, host: stopped, store, transcript: { locate: () => null } });
    assert.equal((await sw.tick()).status, 'applied');
    assert.deepEqual([stopped.restarts.length, binding(root).roles.orchestrator.model], [0, 'gpt-6-astra']);

    await store.request({ role: 'orchestrator', model: 'gpt-6.1-sol', effort: 'high', catalog });
    const failing = Object.assign(fakeHost({ restartError: new Error('codex refused the model') }), { root });
    const sw2 = createOrchestratorSwitch({ projectRoot: root, host: failing, store,
        transcript: { locate: () => ({ runtime: 'codex', file: '/x', sessionId: 'abc' }) }, turnState: () => 'idle' });
    assert.equal((await sw2.tick()).status, 'failed');
    assert.deepEqual(failing.restarts.map((r) => r.model), ['gpt-6.1-sol', 'gpt-6-astra']);
    assert.equal(binding(root).roles.orchestrator.model, 'gpt-6-astra');
    assert.match(store.list().at(-1).error, /refused the model/);
});

test('turn state from the transcript signals each CLI writes', (t) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-turn-'));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const write = (name, records) => { const f = path.join(dir, name); fs.writeFileSync(f, `${records.map((r) => JSON.stringify(r)).join('\n')}\n`); return f; };
    const ev = (type) => ({ type: 'event_msg', payload: { type } });
    assert.equal(transcriptTurnState('codex', write('a.jsonl', [{ type: 'session_meta' }, ev('task_started'), ev('item_completed')])), 'running');
    assert.equal(transcriptTurnState('codex', write('b.jsonl', [ev('task_started'), ev('task_complete')])), 'idle');
    assert.equal(transcriptTurnState('codex', write('c.jsonl', [ev('task_started'), ev('turn_aborted')])), 'idle');
    assert.equal(transcriptTurnState('codex', write('d.jsonl', [{ type: 'session_meta' }])), 'unknown');
    const msg = (type, stop) => ({ type, message: { role: type, ...(stop ? { stop_reason: stop } : {}), content: 'x' } });
    assert.equal(transcriptTurnState('claude', write('e.jsonl', [msg('user'), msg('assistant', 'tool_use'), msg('user')])), 'running');
    assert.equal(transcriptTurnState('claude', write('f.jsonl', [msg('user'), msg('assistant', 'end_turn'),
        { ...msg('user'), isSidechain: true }])), 'idle');
    assert.equal(transcriptTurnState('claude', path.join(dir, 'missing.jsonl')), 'unknown');
});

function request(port, token, { method = 'GET', url, body }) {
    return new Promise((resolve, reject) => {
        const payload = body === undefined ? undefined : JSON.stringify(body);
        const req = http.request({ host: '127.0.0.1', port, method, path: url, headers: { host: `127.0.0.1:${port}`,
            authorization: `Bearer ${token}`, ...(payload ? { 'content-type': 'application/json' } : {}) } }, (res) => {
            let data = '';
            res.on('data', (c) => { data += c; });
            res.on('end', () => resolve({ status: res.statusCode, json: data ? JSON.parse(data) : null }));
        });
        req.on('error', reject);
        req.end(payload);
    });
}

test('omni ui: request, list and cancel a change through the API', async (t) => {
    const root = project(t);
    const home = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-binding-change-home-'));
    t.after(() => fs.rmSync(home, { recursive: true, force: true }));
    const { startUiServer } = require('../lib/ui/server');
    const token = 'binding-change-token-0123456789abcdef';
    const probed = [];
    const squadRegistry = { probe: async (id, ctx) => { probed.push([id, ctx.catalog.dir]); return { models: CATALOG[id] }; },
        probeAll: async (ctx) => { probed.push(['all', ctx.catalog.dir, ctx.catalog.refresh, ctx.includeHidden]);
            return [{ id: 'claude', ready: true, version: { ok: true, version: '2.1.322' }, auth: { state: 'authenticated' }, detect: { found: true },
                models: { ...CATALOG.claude, scanned_at: '2026-11-17T08:00:00.000Z', cached: true,
                    models: [{ id: 'opus', label: 'Opus 5.5', resolvedModel: 'claude-opus-5-5', efforts: ['high'], family: 'anthropic' }] } }]; },
        list: () => [], get: (id) => require('../lib/squad/runtimes').defaultRegistry.get(id) };
    const ui = await startUiServer({ projectRoot: root, token, pty: { spawnPty: null, reason: 'test' }, squadRegistry, homedir: home,
        orchestratorSwitch: false });
    t.after(() => ui.close());
    const bad = await request(ui.port, token, { method: 'POST', url: '/api/binding-changes', body: { role: 'worker-1', model: 'gpt-6-astra' } });
    assert.deepEqual([bad.status, bad.json.code], [400, 'BINDING_CHANGE_MODEL_UNKNOWN']);
    const made = await request(ui.port, token, { method: 'POST', url: '/api/binding-changes', body: { role: 'worker-1', model: 'opus', effort: 'high' } });
    assert.deepEqual([made.status, made.json.status, made.json.to], [201, 'pending', { model: 'opus', effort: 'high' }]);
    assert.deepEqual(probed[0], ['claude', path.join(home, '.omni', 'catalog')]);
    const listed = await request(ui.port, token, { url: '/api/binding-changes' });
    assert.equal(listed.json.changes.length, 1);
    const state = await request(ui.port, token, { url: '/api/state' });
    assert.deepEqual(state.json.binding_changes.map((c) => [c.role, c.status]), [['worker-1', 'pending']]);
    // M4 Runtimes & models: one probe with the catalog cache, hidden rows included, cached for a minute unless rescanned.
    const cat = await request(ui.port, token, { url: '/api/catalog' });
    assert.equal(cat.status, 200);
    assert.deepEqual(cat.json.runtimes[0], { id: 'claude', label: 'Claude Code', ready: true, version: '2.1.322', auth: 'authenticated',
        found: true, efforts: ['low', 'medium', 'high', 'xhigh', 'max'],
        catalog: { ok: true, source: 'list_models', scanned_at: '2026-11-17T08:00:00.000Z', cached: true, stale: false, error: null, note: null },
        models: [{ id: 'opus', label: 'Opus 5.5', resolvedModel: 'claude-opus-5-5', efforts: ['high'], defaultEffort: null }] });
    await request(ui.port, token, { url: '/api/catalog' });
    await request(ui.port, token, { url: '/api/catalog?refresh=1' });
    assert.deepEqual(probed.filter((p) => p[0] === 'all'), [['all', path.join(home, '.omni', 'catalog'), false, true],
        ['all', path.join(home, '.omni', 'catalog'), true, true]]);
    const cancelled = await request(ui.port, token, { method: 'POST', url: `/api/binding-changes/${made.json.change_id}/cancel` });
    assert.deepEqual([cancelled.status, cancelled.json.status], [200, 'cancelled']);
    assert.equal(binding(root).roles.worker[0].model, 'sonnet');
});
