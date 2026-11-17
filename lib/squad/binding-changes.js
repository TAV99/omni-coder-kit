'use strict';

// SPEC-UI-MODELS §4 (M3): change a role's model or effort at any time; it
// applies at that role's next safe point. omni ui records the request here
// (`.omni/runtime/binding-changes.json`); whoever owns the role applies it:
// the daemon for workers (next attempt) and the reviewer (next review), the UI
// for the orchestrator (after its turn). Nothing is hot-swapped: the binding
// file changes only at the safe point, so a running turn never sees it move.
// Only model and effort change here; switching CLI or adding workers is a
// topology change and keeps the stopped-orchestrator binding apply.

const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { readBinding, writeBinding, legacyManifestFields } = require('./bindings');
const { modelAvailable } = require('./runtimes/contract');

const STORE_FILE = path.join('.omni', 'runtime', 'binding-changes.json');
const LOCK_STALE_MS = 10_000;
const MAX_KEPT = 50;
const ROLE = /^(orchestrator|reviewer|worker-[1-9][0-9]?)$/;
const MODEL = /^[A-Za-z0-9][A-Za-z0-9._:[\]-]{0,127}$/;
const EFFORT = /^[a-z]{1,16}$/;

function changeError(code, message, status = 400) {
    return Object.assign(new Error(message), { code, status });
}

// The slot a role names in the binding, or null.
function slotOf(binding, role) {
    if (!binding) return null;
    if (role === 'orchestrator') return binding.roles.orchestrator;
    if (role === 'reviewer') return binding.roles.reviewer || null;
    return binding.roles.worker.find((w) => w.id === role) || null;
}

const pick = (slot) => ({ model: slot.model, ...(slot.effort ? { effort: slot.effort } : {}) });

function createBindingChangeStore({ root, fsImpl = fs, now = () => new Date(), uuid = () => crypto.randomUUID(),
    sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms)) } = {}) {
    const file = path.join(root, STORE_FILE);
    const lockFile = `${file}.lock`;

    function read() {
        try {
            const value = JSON.parse(fsImpl.readFileSync(file, 'utf8'));
            return value && value.schema_version === 1 && Array.isArray(value.changes) ? value : { schema_version: 1, changes: [] };
        } catch {
            return { schema_version: 1, changes: [] };
        }
    }

    function write(value) {
        fsImpl.mkdirSync(path.dirname(file), { recursive: true });
        const temp = `${file}.${process.pid}.${uuid()}.tmp`;
        fsImpl.writeFileSync(temp, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600 });
        fsImpl.renameSync(temp, file);
    }

    // The daemon and omni ui both write: one short exclusive lock file guards a read-modify-write.
    async function locked(fn) {
        fsImpl.mkdirSync(path.dirname(file), { recursive: true });
        for (let tries = 0; ; tries += 1) {
            try {
                fsImpl.writeFileSync(lockFile, String(process.pid), { flag: 'wx', mode: 0o600 });
                break;
            } catch (error) {
                if (error.code !== 'EEXIST') throw error;
                try {
                    if (Date.now() - fsImpl.statSync(lockFile).mtimeMs > LOCK_STALE_MS) { fsImpl.unlinkSync(lockFile); continue; }
                } catch { continue; }
                if (tries > 200) throw changeError('BINDING_CHANGE_BUSY', 'binding change store is locked', 409);
                await sleep(10);
            }
        }
        try {
            const value = read();
            const result = fn(value);
            value.changes = value.changes.slice(-MAX_KEPT);
            write(value);
            return result;
        } finally {
            try { fsImpl.unlinkSync(lockFile); } catch { /* gone */ }
        }
    }

    const list = () => read().changes;
    const pendingFor = (role) => read().changes.filter((c) => c.role === role && c.status === 'pending').at(-1) || null;

    // `catalog(runtime)` answers the runtime's current listModels() result (M2 cache).
    async function request({ role, model, effort, by = 'user', reason, catalog } = {}) {
        if (typeof role !== 'string' || !ROLE.test(role)) throw changeError('BINDING_CHANGE_INVALID', 'role must be orchestrator, reviewer or worker-N');
        if (typeof model !== 'string' || !MODEL.test(model)) throw changeError('BINDING_CHANGE_INVALID', 'choose a model');
        if (effort !== undefined && effort !== null && effort !== '' && !EFFORT.test(effort)) {
            throw changeError('BINDING_CHANGE_INVALID', 'effort is not valid');
        }
        const wantedEffort = effort || undefined;
        const binding = readBinding(root, { fsImpl });
        const slot = slotOf(binding, role);
        if (!slot) throw changeError('BINDING_CHANGE_UNKNOWN_ROLE', `${role} is not bound in this project`, 404);
        if (typeof catalog !== 'function') throw changeError('BINDING_CHANGE_NO_CATALOG', 'no model catalog to check against', 500);
        const listed = await catalog(slot.runtime);
        if (!listed || !listed.ok || !Array.isArray(listed.models)) {
            throw changeError('BINDING_CHANGE_NO_CATALOG', `no model list for ${slot.runtime}: ${listed?.reason || 'scan failed'}`, 409);
        }
        if (!modelAvailable(listed, model)) throw changeError('BINDING_CHANGE_MODEL_UNKNOWN', `${slot.runtime} does not list model ${model}`);
        const entry = listed.models.find((m) => m.id === model);
        if (wantedEffort && entry && Array.isArray(entry.efforts) && !entry.efforts.includes(wantedEffort)) {
            throw changeError('BINDING_CHANGE_EFFORT_UNKNOWN', `${model} takes effort ${entry.efforts.join(', ')}, not ${wantedEffort}`);
        }
        if (wantedEffort && entry && entry.efforts === null && Array.isArray(listed.efforts) && !listed.efforts.includes(wantedEffort)) {
            throw changeError('BINDING_CHANGE_EFFORT_UNKNOWN', `${slot.runtime} does not take effort ${wantedEffort}`);
        }
        const to = { model, ...(wantedEffort ? { effort: wantedEffort } : {}) };
        const from = pick(slot);
        if (from.model === to.model && from.effort === to.effort) {
            throw changeError('BINDING_CHANGE_NOOP', `${role} already runs ${model}${wantedEffort ? ` (${wantedEffort})` : ''}`);
        }
        return locked((value) => {
            const at = now().toISOString();
            // A newer request for the same role replaces the one still waiting.
            for (const c of value.changes) if (c.role === role && c.status === 'pending') Object.assign(c, { status: 'superseded', settled_at: at });
            const change = { change_id: uuid(), role, runtime: slot.runtime, from, to, by,
                ...(typeof reason === 'string' && reason.trim() ? { reason: reason.trim().slice(0, 200) } : {}),
                status: 'pending', requested_at: at };
            value.changes.push(change);
            return change;
        });
    }

    async function cancel(changeId) {
        return locked((value) => {
            const change = value.changes.find((c) => c.change_id === changeId);
            if (!change) throw changeError('BINDING_CHANGE_NOT_FOUND', 'no such change', 404);
            if (change.status !== 'pending') throw changeError('BINDING_CHANGE_SETTLED', `change is already ${change.status}`, 409);
            Object.assign(change, { status: 'cancelled', settled_at: now().toISOString() });
            return change;
        });
    }

    // Records the outcome of a pending change; refuses one that was cancelled or replaced meanwhile.
    async function settle(changeId, patch) {
        return locked((value) => {
            const change = value.changes.find((c) => c.change_id === changeId);
            if (!change || change.status !== 'pending') return null;
            Object.assign(change, patch, { settled_at: now().toISOString() });
            return change;
        });
    }

    return { file, list, pendingFor, request, cancel, settle };
}

// Writes the change into the binding, and into the legacy manifest fields the
// dual engine reads for the first worker and a claude orchestrator.
function applyToBinding(root, change, { fsImpl = fs, now = () => new Date() } = {}) {
    const binding = readBinding(root, { fsImpl });
    const slot = slotOf(binding, change.role);
    if (!slot) throw changeError('BINDING_CHANGE_UNKNOWN_ROLE', `${change.role} is no longer bound`, 409);
    if (slot.runtime !== change.runtime) throw changeError('BINDING_CHANGE_STALE', `${change.role} now runs ${slot.runtime}`, 409);
    slot.model = change.to.model;
    if (change.to.effort) slot.effort = change.to.effort; else delete slot.effort;
    binding.updated_at = now().toISOString();
    writeBinding(root, binding, { fsImpl });
    const manifestFile = path.join(root, '.omni', 'manifest.json');
    const legacy = legacyManifestFields(binding);
    if (legacy && fsImpl.existsSync(manifestFile)) {
        const manifest = JSON.parse(fsImpl.readFileSync(manifestFile, 'utf8'));
        fsImpl.writeFileSync(manifestFile, `${JSON.stringify({ ...manifest, ...legacy }, null, 2)}\n`);
    }
    return binding;
}

module.exports = { STORE_FILE, createBindingChangeStore, applyToBinding, slotOf };
