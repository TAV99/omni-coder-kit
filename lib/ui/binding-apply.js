'use strict';

// Applying the Role Binding editor's candidate from omni ui. Two kinds of change:
// - Topology: a worker added or removed, or a role switched to another CLI.
//   It rewrites the binding and the role mounts through the same runSetup that
//   `omni squad setup` uses, and only while no task is running. A removed worker
//   must not be named by an unfinished task of the current session.
// - Model or effort of a role that keeps its CLI: it becomes a change request
//   (SPEC-UI-MODELS M3), applied at that role's next safe point.
// Workers stay contiguous (worker-1..N): only the last one can be removed.
// The preset stays: switching dual/squad changes the pipeline, which only
// `omni squad setup` rewrites.

const path = require('node:path');
const { readBinding, PRESETS } = require('../squad/bindings');
const { runSetup } = require('../squad/setup');
const { modelAvailable } = require('../squad/runtimes/contract');
const { createAuthorityStore } = require('../dual/authority-store');

const RUNTIME = /^[a-z][a-z0-9-]{1,31}$/;
const MODEL = /^[A-Za-z0-9][A-Za-z0-9._:[\]-]{0,127}$/;
const EFFORT = /^[a-z]{1,16}$/;

function applyError(status, code, message, details) {
    return Object.assign(new Error(message), { status, code, ...(details ? { details } : {}) });
}

const slotsOf = (binding) => {
    const map = new Map([['orchestrator', binding.roles.orchestrator]]);
    for (const worker of binding.roles.worker) map.set(worker.id, worker);
    if (binding.roles.reviewer) map.set('reviewer', binding.roles.reviewer);
    return map;
};
const clean = (slot) => ({ runtime: slot.runtime, model: slot.model, ...(slot.effort ? { effort: slot.effort } : {}) });

// What the person asked for, against the binding in force now.
function planChange(current, candidate) {
    if (!candidate || typeof candidate !== 'object' || !candidate.roles) throw applyError(400, 'BINDING_APPLY_INVALID', 'candidate is required');
    if ((candidate.preset || current.preset) !== current.preset) {
        throw applyError(409, 'BINDING_PRESET_LOCKED', `preset stays ${current.preset}; switching dual/squad needs "omni squad setup" in a terminal`);
    }
    const preset = PRESETS[current.preset];
    const workers = Array.isArray(candidate.roles.worker) ? candidate.roles.worker : [];
    const [min, max] = preset.workers;
    if (workers.length < min || workers.length > max) {
        throw applyError(400, 'BINDING_APPLY_INVALID', `preset ${current.preset} takes ${min === max ? min : `${min}..${max}`} worker(s)`);
    }
    workers.forEach((w, i) => {
        if (w?.id !== `worker-${i + 1}`) throw applyError(400, 'BINDING_APPLY_INVALID', 'workers must be worker-1..N in order');
    });
    if (Boolean(candidate.roles.reviewer) !== preset.reviewer) {
        throw applyError(400, 'BINDING_APPLY_INVALID', preset.reviewer ? 'preset squad needs a reviewer' : 'preset dual has no reviewer');
    }
    const wanted = new Map([['orchestrator', candidate.roles.orchestrator], ...workers.map((w) => [w.id, w]),
        ...(preset.reviewer ? [['reviewer', candidate.roles.reviewer]] : [])]);
    for (const [id, slot] of wanted) {
        if (!slot || !RUNTIME.test(slot.runtime || '') || !MODEL.test(slot.model || '')
            || (slot.effort !== undefined && slot.effort !== null && slot.effort !== '' && !EFFORT.test(slot.effort))) {
            throw applyError(400, 'BINDING_APPLY_INVALID', `${id}: choose a CLI and a model`);
        }
    }
    const before = slotsOf(current);
    const added = [...wanted.keys()].filter((id) => !before.has(id));
    const removed = [...before.keys()].filter((id) => !wanted.has(id));
    const runtimeChanged = [...wanted.keys()].filter((id) => before.has(id) && before.get(id).runtime !== wanted.get(id).runtime);
    const modelChanged = [...wanted.keys()].filter((id) => before.has(id) && !runtimeChanged.includes(id)
        && (before.get(id).model !== wanted.get(id).model || (before.get(id).effort || undefined) !== (wanted.get(id).effort || undefined)));
    return { preset: current.preset, wanted, before, added, removed, runtimeChanged, modelChanged,
        topology: added.length + removed.length + runtimeChanged.length > 0 };
}

function createBindingApplier({ root, registry, store, catalogFor, runSetupImpl = runSetup, homedir, readAuthority,
    orchestratorRunning = () => false } = {}) {
    const derive = readAuthority || (() => {
        try { return createAuthorityStore(path.join(root, '.omni', 'runs', 'dual-authority')).derive(); } catch { return null; }
    });
    let applying = false;

    async function apply(candidate) {
        if (applying) throw applyError(409, 'BINDING_APPLY_BUSY', 'another apply is running');
        applying = true;
        try {
            const current = readBinding(root);
            if (!current) throw applyError(409, 'BINDING_APPLY_NO_BINDING', 'no squad binding — run omni squad setup');
            const plan = planChange(current, candidate);
            if (!plan.topology && plan.modelChanged.length === 0) throw applyError(400, 'BINDING_APPLY_NOOP', 'nothing changed');

            if (plan.topology) {
                const derived = derive();
                const running = Object.values(derived?.leases || {}).filter((lease) => lease.status === 'active');
                if (running.length) {
                    throw applyError(409, 'BINDING_APPLY_BUSY', `a task is running (${[...new Set(running.map((l) => l.task_id))].join(', ')}); add or remove roles once it ends`);
                }
                // A removed worker, or a worker on another CLI, would leave its unfinished tasks without a proven worker.
                const touched = [...plan.removed, ...plan.runtimeChanged].filter((id) => id.startsWith('worker-'));
                const pinned = Object.entries(derived?.tasks || {}).filter(([, task]) => task.owner === 'agy' && task.state !== 'TASK_VERIFIED'
                    && touched.includes(task.worker || 'worker-1'));
                if (pinned.length) {
                    throw applyError(409, 'BINDING_APPLY_IN_USE', `${[...new Set(pinned.map(([, t]) => t.worker || 'worker-1'))].join(', ')} still has unfinished tasks: ${pinned.map(([id]) => id).join(', ')}`);
                }
                if (plan.runtimeChanged.includes('orchestrator') && orchestratorRunning()) {
                    throw applyError(409, 'BINDING_APPLY_ORCHESTRATOR_RUNNING', 'stop the orchestrator before switching it to another CLI');
                }
                // New roles and CLI switches are checked against the scan now; model changes are checked by their request.
                for (const id of [...plan.added, ...plan.runtimeChanged]) {
                    const slot = plan.wanted.get(id);
                    const listed = await catalogFor(slot.runtime);
                    if (!modelAvailable(listed, slot.model)) throw applyError(400, 'BINDING_CHANGE_MODEL_UNKNOWN', `${id}: ${slot.runtime} does not list model ${slot.model}`);
                }
                // Roles whose model changes keep their current slot here: the request moves them at their safe point.
                const binds = [...plan.wanted.keys()].map((id) => {
                    const slot = plan.modelChanged.includes(id) ? plan.before.get(id) : plan.wanted.get(id);
                    return `${id}=${slot.runtime}:${slot.model}${slot.effort ? `:${slot.effort}` : ''}`;
                });
                const workers = [...plan.wanted.keys()].filter((id) => id.startsWith('worker-')).length;
                await runSetupImpl({ projectRoot: root, preset: plan.preset, workers, binds, yes: true, displace: false,
                    registry, ...(homedir ? { homedir } : {}) });
            }

            const requests = [];
            const errors = [];
            for (const id of plan.modelChanged) {
                const slot = plan.wanted.get(id);
                try {
                    requests.push(await store.request({ role: id, model: slot.model, effort: slot.effort || undefined, by: 'user',
                        reason: 'Role Binding editor', catalog: catalogFor }));
                } catch (error) {
                    errors.push({ role: id, code: error.code || 'BINDING_CHANGE_FAILED', message: error.message });
                }
            }
            return { ok: errors.length === 0, added: plan.added, removed: plan.removed, runtime_changed: plan.runtimeChanged,
                requests, errors, binding: readBinding(root) ? [...slotsOf(readBinding(root))].map(([id, slot]) => ({ id, ...clean(slot) })) : [] };
        } finally {
            applying = false;
        }
    }

    return { apply };
}

module.exports = { createBindingApplier, planChange };
