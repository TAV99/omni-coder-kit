'use strict';

// The Role Binding editor's Apply from omni ui: adding or removing workers and
// switching a role's CLI go through runSetup while no task runs; a model or
// effort change becomes a change request applied at the role's safe point.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createBindingApplier, planChange } = require('../lib/ui/binding-apply');
const { createBindingChangeStore } = require('../lib/squad/binding-changes');
const { writeBinding, readBinding } = require('../lib/squad/bindings');

const CATALOG = {
    codex: { ok: true, source: 'app-server', models: [{ id: 'gpt-6.1-sol', efforts: ['low', 'high'] }, { id: 'gpt-6-astra', efforts: ['high'] }] },
    claude: { ok: true, source: 'list_models', fullIdPrefix: 'claude-', models: [{ id: 'sonnet', efforts: ['low', 'high'] }, { id: 'opus', efforts: ['high', 'max'] }] },
};
const catalogFor = async (runtime) => CATALOG[runtime];

function project(t, workers = 1) {
    const root = fs.realpathSync.native(fs.mkdtempSync(path.join(os.tmpdir(), 'omni-binding-apply-')));
    t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    writeBinding(root, { schema_version: 1, preset: 'squad', updated_at: '2026-11-17T00:00:00Z', roles: {
        orchestrator: { runtime: 'codex', model: 'gpt-6.1-sol', effort: 'high' },
        worker: Array.from({ length: workers }, (_, i) => ({ id: `worker-${i + 1}`, runtime: 'claude', model: 'sonnet', effort: 'low' })),
        reviewer: { runtime: 'codex', model: 'gpt-6.1-sol', effort: 'high' } } });
    return root;
}

// runSetup stand-in: writes the binding it was asked for, as runSetup does.
function fakeSetup(root, calls) {
    return async ({ preset, workers, binds, yes, displace }) => {
        calls.push({ preset, workers, binds, yes, displace });
        const slot = (id) => { const b = binds.find((x) => x.startsWith(`${id}=`)); const [runtime, model, effort] = b.split('=')[1].split(':');
            return { runtime, model, ...(effort ? { effort } : {}) }; };
        writeBinding(root, { schema_version: 1, preset, updated_at: '2026-11-17T01:00:00Z', roles: { orchestrator: slot('orchestrator'),
            worker: Array.from({ length: workers }, (_, i) => ({ id: `worker-${i + 1}`, ...slot(`worker-${i + 1}`) })), reviewer: slot('reviewer') } });
    };
}

const candidateOf = (binding) => structuredClone({ schema_version: 1, preset: binding.preset, roles: binding.roles });

test('plan: workers stay worker-1..N within the preset, the preset stays, every slot names a CLI and a model', (t) => {
    const current = readBinding(project(t, 2));
    const c = candidateOf(current);
    assert.throws(() => planChange(current, { ...c, preset: 'dual' }), { code: 'BINDING_PRESET_LOCKED' });
    assert.throws(() => planChange(current, { ...c, roles: { ...c.roles, worker: [c.roles.worker[1]] } }), /worker-1..N in order/);
    assert.throws(() => planChange(current, { ...c, roles: { ...c.roles, worker: [] } }), /takes 1..8 worker/);
    assert.throws(() => planChange(current, { ...c, roles: { ...c.roles, reviewer: null } }), /needs a reviewer/);
    const empty = candidateOf(current);
    empty.roles.worker.push({ id: 'worker-3', runtime: '', model: '' });
    assert.throws(() => planChange(current, empty), /worker-3: choose a CLI and a model/);
    const grown = candidateOf(current);
    grown.roles.worker.push({ id: 'worker-3', runtime: 'codex', model: 'gpt-6-astra' });
    grown.roles.worker[0].model = 'opus';
    grown.roles.reviewer.runtime = 'claude';
    grown.roles.reviewer.model = 'opus';
    const plan = planChange(current, grown);
    assert.deepEqual([plan.added, plan.removed, plan.runtimeChanged, plan.modelChanged, plan.topology],
        [['worker-3'], [], ['reviewer'], ['worker-1'], true]);
});

test('apply: adding a worker runs setup with the new count; model changes of kept roles wait as requests', async (t) => {
    const root = project(t, 1);
    const calls = [];
    const store = createBindingChangeStore({ root });
    const applier = createBindingApplier({ root, store, catalogFor, runSetupImpl: fakeSetup(root, calls), readAuthority: () => null });
    const c = candidateOf(readBinding(root));
    c.roles.worker.push({ id: 'worker-2', runtime: 'codex', model: 'gpt-6-astra', effort: 'high' });
    c.roles.worker[0].model = 'opus';
    c.roles.worker[0].effort = 'max';
    const result = await applier.apply(c);
    assert.deepEqual([result.ok, result.added, result.removed, result.runtime_changed], [true, ['worker-2'], [], []]);
    // worker-1 keeps sonnet in the binding until its next attempt; worker-2 is written as picked
    assert.deepEqual(calls[0], { preset: 'squad', workers: 2, yes: true, displace: false, binds: ['orchestrator=codex:gpt-6.1-sol:high',
        'worker-1=claude:sonnet:low', 'worker-2=codex:gpt-6-astra:high', 'reviewer=codex:gpt-6.1-sol:high'] });
    assert.deepEqual(result.requests.map((r) => [r.role, r.to]), [['worker-1', { model: 'opus', effort: 'max' }]]);
    assert.deepEqual(readBinding(root).roles.worker.map((w) => [w.id, w.model]), [['worker-1', 'sonnet'], ['worker-2', 'gpt-6-astra']]);
    // removing the last worker again
    const back = candidateOf(readBinding(root));
    back.roles.worker.pop();
    assert.deepEqual((await applier.apply(back)).removed, ['worker-2']);
    assert.equal(calls[1].workers, 1);
    await assert.rejects(applier.apply(candidateOf(readBinding(root))), { code: 'BINDING_APPLY_NOOP' });
});

test('apply: only model/effort changes never touch the binding or need the squad idle', async (t) => {
    const root = project(t, 1);
    const calls = [];
    const store = createBindingChangeStore({ root });
    const busy = () => ({ leases: { L: { status: 'active', task_id: 'LANDING-4' } }, tasks: {} });
    const applier = createBindingApplier({ root, store, catalogFor, runSetupImpl: fakeSetup(root, calls), readAuthority: busy });
    const c = candidateOf(readBinding(root));
    c.roles.orchestrator.model = 'gpt-6-astra';
    c.roles.worker[0].model = 'claude-opus-4-8';
    c.roles.reviewer.model = 'not-a-model';
    const result = await applier.apply(c);
    assert.equal(calls.length, 0);
    assert.deepEqual(result.requests.map((r) => r.role), ['orchestrator', 'worker-1']);
    assert.deepEqual(result.errors.map((e) => [e.role, e.code]), [['reviewer', 'BINDING_CHANGE_MODEL_UNKNOWN']]);
    assert.equal(result.ok, false);
});

test('apply: topology waits for running tasks, keeps workers that unfinished tasks need, and checks new models', async (t) => {
    const root = project(t, 2);
    const calls = [];
    const store = createBindingChangeStore({ root });
    let derived = { leases: { L: { status: 'active', task_id: 'LANDING-4' } }, tasks: {} };
    let running = false;
    const applier = createBindingApplier({ root, store, catalogFor, runSetupImpl: fakeSetup(root, calls), readAuthority: () => derived,
        orchestratorRunning: () => running });
    const shrink = candidateOf(readBinding(root));
    shrink.roles.worker.pop();
    await assert.rejects(applier.apply(shrink), { code: 'BINDING_APPLY_BUSY', message: /LANDING-4/ });
    derived = { leases: {}, tasks: { 'LANDING-5': { owner: 'agy', worker: 'worker-2', state: 'ROUTED' }, 'LANDING-1': { owner: 'agy', state: 'TASK_VERIFIED' } } };
    await assert.rejects(applier.apply(shrink), { code: 'BINDING_APPLY_IN_USE', message: /worker-2 still has unfinished tasks: LANDING-5/ });
    // a legacy task without a worker belongs to worker-1, which a CLI switch would strand
    derived = { leases: {}, tasks: { 'LANDING-6': { owner: 'agy', state: 'ROUTED' } } };
    const switched = candidateOf(readBinding(root));
    switched.roles.worker[0] = { id: 'worker-1', runtime: 'codex', model: 'gpt-6.1-sol' };
    await assert.rejects(applier.apply(switched), { code: 'BINDING_APPLY_IN_USE', message: /worker-1/ });
    derived = null;
    const unknown = candidateOf(readBinding(root));
    unknown.roles.worker.push({ id: 'worker-3', runtime: 'claude', model: 'gpt-6.1-sol' });
    await assert.rejects(applier.apply(unknown), { code: 'BINDING_CHANGE_MODEL_UNKNOWN' });
    running = true;
    const orch = candidateOf(readBinding(root));
    orch.roles.orchestrator = { runtime: 'claude', model: 'opus', effort: 'high' };
    await assert.rejects(applier.apply(orch), { code: 'BINDING_APPLY_ORCHESTRATOR_RUNNING' });
    running = false;
    assert.deepEqual((await applier.apply(orch)).runtime_changed, ['orchestrator']);
    assert.equal(readBinding(root).roles.orchestrator.runtime, 'claude');
    assert.equal(calls.length, 1);
});

test('editor helpers: tabs follow the candidate, workers grow and shrink at the end within the preset', async () => {
    const { roleIds, workerLimits, addWorker, removeLastWorker, applySummary } = await import('../lib/ui/static/workspace/binding-editor.mjs');
    const presets = { dual: { workers: [1, 1], reviewer: false }, squad: { workers: [1, 3], reviewer: true } };
    const c = { preset: 'squad', roles: { orchestrator: { runtime: 'codex', model: 'x' }, worker: [{ id: 'worker-1', runtime: 'claude', model: 'sonnet' }],
        reviewer: { runtime: 'codex', model: 'x' } } };
    assert.deepEqual(roleIds(c), ['orchestrator', 'worker-1', 'reviewer']);
    assert.equal(removeLastWorker(c, presets), null, 'the last worker of the minimum stays');
    assert.equal(addWorker(c, presets), 'worker-2');
    assert.deepEqual(c.roles.worker[1], { id: 'worker-2', runtime: '', model: '' }, 'a new worker is not pre-filled');
    assert.equal(addWorker(c, presets), 'worker-3');
    assert.equal(addWorker(c, presets), null);
    assert.deepEqual(workerLimits(c, presets), { min: 1, max: 3, count: 3, canAdd: false, canRemove: true, last: 'worker-3' });
    assert.deepEqual(roleIds(c), ['orchestrator', 'worker-1', 'worker-2', 'worker-3', 'reviewer']);
    assert.equal(removeLastWorker(c, presets), 'worker-3');
    const dual = { preset: 'dual', roles: { orchestrator: {}, worker: [{ id: 'worker-1' }] } };
    assert.deepEqual([roleIds(dual), workerLimits(dual, presets).canAdd], [['orchestrator', 'worker-1'], false]);
    assert.deepEqual(applySummary({ added: ['worker-2'], removed: [], runtime_changed: ['reviewer'],
        requests: [{ role: 'worker-1', to: { model: 'opus', effort: 'max' } }, { role: 'orchestrator', to: { model: 'gpt-6-astra' } }],
        errors: [{ role: 'reviewer', message: 'codex does not list model y' }] }), [
        'Đã thêm: worker-2', 'Đã đổi CLI: reviewer', 'worker-1 → opus (max): chờ áp dụng ở attempt tiếp theo của worker-1',
        'orchestrator → gpt-6-astra: chờ áp dụng ở cuối lượt hiện tại', '⚠ reviewer: codex does not list model y']);
    assert.deepEqual(applySummary({}), ['Không có gì thay đổi']);
    const source = fs.readFileSync(path.join(__dirname, '..', 'lib', 'ui', 'static', 'workspace', 'binding-editor.mjs'), 'utf8');
    assert.doesNotMatch(source, /data-role="worker-1"|Worker 01/, 'no hard-coded role tabs');
});
