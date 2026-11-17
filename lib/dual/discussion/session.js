'use strict';

const {
    DiscussionError, validateId, validateSafeNonNegativeInt,
    validateBinding, validateBindingPair, validateSnapshot,
} = require('./contracts');
const { resolveConfiguredWorkerModel, resolveConfiguredWorkerEffort, resolveConfiguredWorkerRuntime,
    effectiveWorkerEffort, workerConfigurationError } = require('../agy-model');
const { createDiscussionRelay } = require('./relay');
const { inspectJournal } = require('./journal');
const { createCodexAdapter, seedCodexConversation } = require('./live-codex-invoke');
const { workerSlotAdapter, workerSlotSeed } = require('./worker-slot');

// Returns the relay's ordered pair: Astra first, Argon second.
// Explicit provider profiles can also come from the configured workspace.
function resolveWorkerConfiguration(options) {
    const seedOptions = options.agy?.seedOptions ?? {};
    const root = options.workspaceRoot ?? seedOptions.cwd;
    const configured = { ...seedOptions, ...options,
        workerModel: options.models?.agy ?? options.workerModel ?? seedOptions.workerModel,
        workerEffort: options.efforts?.agy ?? options.workerEffort ?? seedOptions.workerEffort,
        model: seedOptions.model, effort: seedOptions.effort };
    const model = resolveConfiguredWorkerModel(root, configured);
    const effort = resolveConfiguredWorkerEffort(root, configured);
    const runtime = resolveConfiguredWorkerRuntime(root, { workerRuntime: options.workerRuntime });
    const error = workerConfigurationError(model, effort, runtime);
    if (error) throw new DiscussionError('DUAL_WORKER_CONFIGURATION_MISSING', error);
    // Bindings need an effort string even where the model fixes or refuses one (H7).
    return { model, effort: effectiveWorkerEffort(model, effort, runtime), runtime };
}
function buildBindings({ sessionId, taskId, planRevision, snapshotSha256,
    codexConversationId, agyConversationId, models = {}, efforts = {}, workspaceRoot, execution }) {
    const worker = resolveWorkerConfiguration({ models, efforts, workspaceRoot });
    const shared = {
        session_id: sessionId,
        task_id: taskId,
        plan_revision: planRevision,
        snapshot_sha256: snapshotSha256,
        ...(execution !== undefined ? { execution } : {}),
    };
    // M1: the asking side runs on the orchestrator's CLI, the answering side on the worker's.
    const askingRuntime = (() => {
        try { return require('../../squad/bindings').readBinding(workspaceRoot)?.roles?.orchestrator?.runtime || 'codex'; } catch { return 'codex'; }
    })();
    const astra = validateBinding({
        ...shared, provider: 'codex', runtime: askingRuntime, role: 'astra',
        model: models.codex ?? 'gpt-6.1-sol', effort: 'medium',
        conversation_id: codexConversationId,
    });
    const argon = validateBinding({
        ...shared, provider: 'agy', runtime: worker.runtime, role: 'argon',
        model: worker.model, effort: worker.effort,
        conversation_id: agyConversationId,
    });
    return validateBindingPair([astra, argon], snapshotSha256).bindings;
}

async function createDiscussionSession(options = {}) {
    if (options.enabled !== true) {
        return { enabled: false };
    }

    validateId(options.sessionId, 'sessionId');
    validateId(options.taskId, 'taskId');
    validateSafeNonNegativeInt(options.planRevision, 'planRevision');
    const hostPorts = options.hostPorts;
    if (!hostPorts || typeof hostPorts !== 'object'
        || !hostPorts.authority || typeof hostPorts.authority !== 'object'
        || typeof hostPorts.authority.check !== 'function'
        || !hostPorts.capabilityVerifier || typeof hostPorts.capabilityVerifier !== 'object'
        || typeof hostPorts.capabilityVerifier.verify !== 'function'
        || typeof hostPorts.capabilityVerifier.verifyRecovery !== 'function') {
        throw new DiscussionError('INVALID_INPUT', 'hostPorts requires authority.check() and capabilityVerifier.verify()/verifyRecovery()');
    }
    if (typeof options.stateDir !== 'string' || options.stateDir.trim().length === 0) {
        throw new DiscussionError('INVALID_INPUT', 'stateDir must be a non-empty string');
    }

    const snapshot = validateSnapshot(options.snapshot, options.limits);
    let codex = options.codex || {};
    let agy = options.agy || {};
    if (options.reclaimStaleOwner === true) {
        if (options.execution !== undefined) {
            throw new DiscussionError('INVALID_INPUT', 'Stale-owner recovery is restricted to shared discussions');
        }
        const view = await inspectJournal({ stateDir: options.stateDir,
            maxBytes: options.limits?.maxJournalBytes, maxEvents: options.limits?.maxEvents });
        if (view.events.length > 0) {
            const registered = view.events[0].event;
            if (registered.type !== 'registered' || !Array.isArray(registered.bindings)) {
                throw new DiscussionError('JOURNAL_INVALID', 'Recovery requires registered bindings');
            }
            // Bindings are rebuilt with the unchanged configuration resolution below;
            // relay replay validates exact registration equality before any dispatch.
            const ids = Object.fromEntries(registered.bindings.map(b => [b.provider, b.conversation_id]));
            if (!ids.codex || !ids.agy) throw new DiscussionError('JOURNAL_INVALID', 'Recovery conversation IDs are missing');
            codex = { ...codex, conversationId: ids.codex };
            agy = { ...agy, conversationId: ids.agy };
        } else if (view.locked) {
            throw new DiscussionError('JOURNAL_INVALID', 'Cannot reseed an abandoned execution without registration');
        }
    }
    // Never start provider seeds merely to discover an existing owner lock.
    // Explicit IDs retain the existing offline/reopen API behavior.
    if (options.reclaimStaleOwner !== true && (!codex.conversationId || !agy.conversationId)) {
        const view = await inspectJournal({ stateDir: options.stateDir,
            maxBytes: options.limits?.maxJournalBytes, maxEvents: options.limits?.maxEvents });
        if (view.locked || view.events.length > 0) {
            throw new DiscussionError('OWNER_BUSY', 'Existing discussion requires explicit recovery or original conversation IDs');
        }
    }
    const seeds = options.seeds || {};
    const worker = resolveWorkerConfiguration(options);
    const conversationIds = {};
    try {
        conversationIds.codex = codex.conversationId
            ?? (await (seeds.codex ?? seedCodexConversation)(codex.seedOptions)).conversationId;
        conversationIds.agy = agy.conversationId
            ?? (await (seeds.agy ?? workerSlotSeed(worker.runtime))({ ...agy.seedOptions, model: worker.model, effort: worker.effort,
                workerModel: worker.model, workerEffort: worker.effort })).conversationId;
        const bindings = buildBindings({
            sessionId: options.sessionId,
            taskId: options.taskId,
            planRevision: options.planRevision,
            snapshotSha256: snapshot.sha256,
            codexConversationId: conversationIds.codex,
            agyConversationId: conversationIds.agy,
            models: { ...options.models, agy: worker.model },
            efforts: { ...options.efforts, agy: worker.effort },
            execution: options.execution,
        });
        const adapterOptions = options.adapterOptions || {};
        const adapters = options.adapters || {
            codex: createCodexAdapter(adapterOptions.codex),
            agy: workerSlotAdapter(worker.runtime, adapterOptions.agy),
        };
        const relay = await createDiscussionRelay({
            enabled: true,
            stateDir: options.stateDir,
            bindings,
            snapshot,
            adapters,
            authority: hostPorts.authority,
            capabilityVerifier: hostPorts.capabilityVerifier,
            limits: options.limits,
            clock: options.clock,
            syncHook: options.syncHook,
            reclaimStaleOwner: options.reclaimStaleOwner,
        });

        return {
            enabled: true,
            relay,
            bindings,
            conversationIds,
            async close() {
                await relay.close();
            },
        };
    } catch (err) {
        err.details = { ...(err.details || {}), conversationIds: { ...conversationIds } };
        throw err;
    }
}

module.exports = { createDiscussionSession, buildBindings };
