'use strict';

// SPEC-UI-MODELS §4 (M3): the daemon side of "change at any time". A pending
// worker change applies at that worker's next attempt, once none of its
// attempts is running: reprobe the new model, write the binding, and record
// `binding.change.applied` with the new capability. A reviewer change applies
// at the next review. A failed reprobe leaves the old model running and says why.

const os = require('node:os');
const { createBindingChangeStore, applyToBinding, slotOf } = require('../squad/binding-changes');
const { readBinding } = require('../squad/bindings');
const { modelAvailable } = require('../squad/runtimes/contract');
const { capabilityKey } = require('./agy-model');

// Version and model acceptance, the same two facts the capability preflight proves.
async function probeWorkerCapability({ runtime: runtimeId, model, registry = require('../squad/runtimes').defaultRegistry,
    ctx = {} }) {
    const runtime = registry.get(runtimeId);
    const probeCtx = require('../squad/runtimes/contract').probeContext({ homedir: os.homedir(), includeHidden: true, ...ctx });
    const resolved = require('../squad/runtimes/resolve-binary').resolveBinary(runtime.binary, probeCtx);
    if (!resolved.found) return { ok: false, reason: resolved.reason || `${runtimeId} not found` };
    const withBinary = { ...probeCtx, resolved };
    const version = await runtime.version(withBinary);
    if (!version.ok) return { ok: false, reason: version.reason || `${runtimeId} --version failed` };
    const listed = await runtime.listModels(withBinary);
    if (!modelAvailable(listed, model)) return { ok: false, reason: `${runtimeId} ${version.version} does not list model ${model}` };
    return { ok: true, capability: { runtime: runtimeId, version: version.version, model } };
}

// The binding role a task runs under: its named worker, else the first worker
// (legacy plans name none and run the manifest worker, which mirrors worker-1).
function workerRoleOf(binding, task) {
    if (typeof task.worker === 'string' && task.worker) return task.worker;
    return binding?.roles.worker[0]?.id || null;
}

function createBindingChangeApplier({ workspaceRoot, store = null, probe = probeWorkerCapability, fsImpl } = {}) {
    const changes = store || createBindingChangeStore({ root: workspaceRoot, ...(fsImpl ? { fsImpl } : {}) });
    const fsOpt = fsImpl ? { fsImpl } : {};

    // Called before an isolated attempt takes its lease. Returns what happened, or null.
    async function beforeWorkerAttempt({ authorityStore, taskId }) {
        let binding;
        try { binding = readBinding(workspaceRoot, fsOpt); } catch { return null; }
        const current = authorityStore.derive();
        const task = current.tasks[taskId];
        if (!task || task.revision_id) return null;
        const role = workerRoleOf(binding, task);
        const change = role && changes.pendingFor(role);
        if (!change) return null;
        const details = current.capability?.details || {};
        const key = capabilityKey(details, task.worker);
        const busy = Object.values(current.leases || {}).some((lease) => lease.status === 'active'
            && current.tasks[lease.task_id] && capabilityKey(details, current.tasks[lease.task_id].worker) === key);
        if (busy) return { status: 'deferred', reason: 'worker_busy', change };
        const slot = slotOf(binding, role);
        if (!slot || slot.runtime !== change.runtime) {
            await changes.settle(change.change_id, { status: 'failed', error: `${role} no longer runs ${change.runtime}` });
            return { status: 'failed', change };
        }
        const probed = await probe({ runtime: change.runtime, model: change.to.model });
        if (!probed.ok) {
            await changes.settle(change.change_id, { status: 'failed', error: String(probed.reason).slice(0, 400) });
            return { status: 'failed', reason: probed.reason, change };
        }
        const attempt = task.isolatedWorkspace?.attempt || task.correction?.attempt || 1;
        applyToBinding(workspaceRoot, change, fsOpt);
        try {
            authorityStore.append({ schema_version: 2, type: 'binding.change.applied', change_id: change.change_id, role,
                from: change.from, model: change.to.model, ...(change.to.effort ? { effort: change.to.effort } : {}),
                task_id: taskId, attempt, capability_key: key, capability: probed.capability });
        } catch (error) {
            // The ledger refused: put the binding back so configuration and proof never disagree.
            applyToBinding(workspaceRoot, { ...change, to: change.from }, fsOpt);
            await changes.settle(change.change_id, { status: 'failed', error: `ledger refused the change: ${error.message}`.slice(0, 400) });
            return { status: 'failed', change };
        }
        await changes.settle(change.change_id, { status: 'applied', applied_to: { task_id: taskId, attempt } });
        return { status: 'applied', change };
    }

    // Called before an independent review reads the reviewer binding.
    async function beforeReview({ authorityStore, taskId } = {}) {
        const change = changes.pendingFor('reviewer');
        if (!change) return null;
        applyToBinding(workspaceRoot, change, fsOpt);
        if (authorityStore && taskId) {
            try {
                authorityStore.append({ schema_version: 2, type: 'binding.change.applied', change_id: change.change_id,
                    role: 'reviewer', from: change.from, model: change.to.model,
                    ...(change.to.effort ? { effort: change.to.effort } : {}), task_id: taskId });
            } catch { /* the review meta still records the model it ran */ }
        }
        await changes.settle(change.change_id, { status: 'applied', applied_to: { review_of: taskId || null } });
        return { status: 'applied', change };
    }

    return { beforeWorkerAttempt, beforeReview, store: changes };
}

module.exports = { createBindingChangeApplier, probeWorkerCapability, workerRoleOf };
