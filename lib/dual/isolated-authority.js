'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { resolveConfiguredWorkerModel, resolveConfiguredWorkerEffort, resolveConfiguredWorkerRuntime, workerConfigurationError, workerCapability, contractCapabilityProven } = require('./agy-model');
const { roleBudget } = require('./role-budget');
const { takeNotes } = require('./inbox');
const { runIsolatedTask } = require('./isolated-runner');
const { collectTaskResult, collectTaskResultAsync, readTaskBinding, validateTaskPath } = require('./task-workspace');
const { taskReadiness } = require('./task-scheduler');
const { unansweredQuestions } = require('./task-messages');
const { recordTaskOutcome } = require('./task-correction');
const { createTrackedSpawn, releaseSettledTaskLease, confirmedDead, confirmedProcessGroupDead } = require('./task-processes');
const { assertOperationAuthorized, listOperations } = require('./operation-lifecycle');
const { defaultSleepGuard } = require('./sleep-guard');

function fail(code, message) { const error = new Error(message); error.code = code; throw error; }

// The recorded reason a worker run failed, so the controller need not read
// worker files to find it (omni-p8-test: coverage errors lived only there).
// Validation errors or the message, paths and bearer tokens redacted; at most ~1 KiB.
// A discussion whose close could not prove quiescence keeps its operation
// unsettled for recovery. The exception is a turn watchdog abort: every spawn
// records its intent before it starts, so when every tracked child of the run
// has exited the ledger itself proves nothing is live (omni-p8-test 9d288f0b:
// a scout turn that never dispatched left the lease to expire into
// NEEDS_PROCESS_EVIDENCE and blocked the session).
// OUTCOME_UNKNOWN: a discussion turn the adapter timed out and killed (P8 LANDING-4,
// 2026-11-21: two agy scout calls hit the 110 s limit; the run was never settled and
// its lease expired into NEEDS_PROCESS_EVIDENCE under a live daemon).
const WATCHDOG_ABORTS = new Set(['DUAL_NO_WRITE_PROGRESS', 'DUAL_TURN_STALLED', 'OUTCOME_UNKNOWN']);
function quiescentByLedger(executionError, children) {
    if (executionError?.discussionQuiescent !== false) return true;
    return WATCHDOG_ABORTS.has(executionError.code) && children.every((child) => child.state === 'exited');
}

function failureCause(error) {
    const errors = Array.isArray(error?.details?.errors) ? error.details.errors.filter((item) => typeof item === 'string') : [];
    const text = errors.length ? errors.slice(0, 8).join('; ')
        : (typeof error?.message === 'string' ? error.message : '');
    const safe = text.replace(/bearer\s+\S+/gi, '[REDACTED_TOKEN]').replace(/(?:[A-Za-z]:)?[\\/][^\s'"`)]+/g, '[path]')
        .replace(/\s+/g, ' ').trim().slice(0, 1024);
    return safe ? `: ${safe}` : '';
}

// A discussion seed that failed outright (not a kill mid-seed, which task
// recovery retries as DUAL_WORKER_EXECUTION_FAILED) never reached worker work:
// it is a harness launch failure (omni-p8-test b9269199 was refused correction).
function isSeedFailure(error) {
    const message = typeof error?.message === 'string' ? error.message : '';
    return !error?.code && /^(Codex|AGY|Claude) seed (process )?failed\b/.test(message)
        && !/exit(Code)?=null|timedOut=true/.test(message);
}
const sha = (bytes) => crypto.createHash('sha256').update(bytes).digest('hex');
const isCancellation = (error) => Boolean(error?.name === 'AbortError'
    || ['ABORT_ERR', 'ECANCELED', 'ERR_CANCELED', 'DUAL_PRIVATE_SETUP_ABORTED'].includes(error?.code));
const taskContract = (task) => JSON.stringify(['goal', 'owner', 'model', 'effort', 'risk', 'execution_mode', 'allowed_files',
    'generated_outputs', 'context_files', 'deny_patterns', 'validation_commands', 'behavior_commands', 'qc_evidence', 'depends_on', 'correction', 'dependency_mode'].map((key) => task[key]));

function isKillCausedExecutionOutcome(task, events) {
    if (!task || typeof task !== 'object' || !task.lastOutcome
        || task.lastOutcome.status !== 'FAILED' || task.lastOutcome.code !== 'DUAL_WORKER_EXECUTION_FAILED'
        || task.lastOutcome.attempt !== (task.isolatedWorkspace?.attempt || task.correction?.attempt || 1)
        || !task.isolatedWorkspace || task.isolatedHandoff || task.correction
        || !Array.isArray(events) || events.length === 0) return false;
    const failures = events.filter((event) => event?.type === 'phase.failed');
    return failures.every((event) => event.retryable === true)
        && failures.some((event) => ['scout', 'review'].includes(event.phase)
            && event.retryable === true && event.error_code === 'DUAL_DISCUSSION_FAILED'
            && !events.some((completed) => completed?.type === 'phase.completed' && completed.phase === event.phase));
}

function resolveKillDiscussionRecovery(workspaceRoot, task) {
    try {
        const { binding, workerRoot } = readTaskBinding(workspaceRoot, task.isolatedWorkspace.reference);
        const attempt = task.isolatedWorkspace?.attempt || task.correction?.attempt || 1;
        if (binding.taskId !== task.task_id || binding.attempt !== attempt) return null;
        const events = fs.readFileSync(path.join(workerRoot, '.omni/codex-gemini/runs', task.task_id, 'events.ndjson'), 'utf8')
            .split('\n').filter((line) => line.trim()).map((line) => JSON.parse(line));
        if (!isKillCausedExecutionOutcome(task, events)) return null;
        const qualifying = events.filter((event) => event?.type === 'phase.failed'
            && ['scout', 'review'].includes(event.phase) && event.retryable === true
            && event.error_code === 'DUAL_DISCUSSION_FAILED'
            && !events.some((completed) => completed?.type === 'phase.completed' && completed.phase === event.phase));
        const last = qualifying[qualifying.length - 1];
        return { recoveryPhase: last.phase, recoveryErrorCode: last.error_code };
    } catch {
        return null;
    }
}

function readAuthorityHandoffWithResult(workspaceRoot, task, expected, result) {
    const record = task.isolatedHandoff;
    validateTaskPath(workspaceRoot, record.handoff_path);
    const bytes = fs.readFileSync(path.join(workspaceRoot, record.handoff_path));
    if (sha(bytes) !== record.handoff_sha256) fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Handoff changed since authority recorded it');
    const handoff = JSON.parse(bytes.toString('utf8'));
    if (handoff.result.resultSha256 !== record.result_sha256
        || handoff.reference.bindingSha256 !== task.isolatedWorkspace.reference.bindingSha256) {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Handoff does not match prepared authority binding');
    }
    const { binding, workerRoot } = readTaskBinding(workspaceRoot, task.isolatedWorkspace.reference);
    if (binding.revisionId !== task.revision_id || binding.contractDigest !== task.contract_sha256
        || !expected || binding.sessionId !== expected.sessionId || binding.planRevision !== expected.planRevision
        || binding.taskId !== task.task_id || binding.attempt !== record.attempt
        || JSON.stringify(binding.allowedFiles) !== JSON.stringify(task.allowed_files)
        || JSON.stringify(binding.generated_outputs || []) !== JSON.stringify(task.generated_outputs || [])) {
        fail('DUAL_ISOLATED_AUTHORITY_STALE', 'Handoff belongs to an earlier task revision or scope');
    }
    const contractPath = `${path.posix.dirname(task.isolatedWorkspace.reference.bindingPath)}/worker-contract.json`;
    validateTaskPath(workspaceRoot, contractPath);
    const contractBytes = fs.readFileSync(path.join(workspaceRoot, contractPath));
    if (sha(contractBytes) !== task.isolatedWorkspace.reference.workerContractSha256) {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Prepared worker contract hash changed');
    }
    const contract = JSON.parse(contractBytes.toString('utf8'));
    const workerModel = resolveConfiguredWorkerModel(workspaceRoot, { model: task.model, worker: task.worker });
    const workerEffort = resolveConfiguredWorkerEffort(workspaceRoot, { effort: task.effort, worker: task.worker });
    const configurationError = workerConfigurationError(workerModel, workerEffort, resolveConfiguredWorkerRuntime(workspaceRoot, { worker: task.worker }));
    if (configurationError) fail('DUAL_WORKER_CONFIG_MISSING', configurationError);
    // M3: an attempt that ran before a model change is still checked against the capability it was authorized with.
    if (!contractCapabilityProven(expected.capability?.details, task.worker, contract.capability, { model: workerModel, effort: workerEffort })
        || contract.spec.goal !== task.goal
        || JSON.stringify(contract.spec.allowed_files) !== JSON.stringify(task.allowed_files)
        || JSON.stringify(contract.spec.generated_outputs || []) !== JSON.stringify(task.generated_outputs || [])
        || JSON.stringify(contract.spec.context_files || []) !== JSON.stringify(task.context_files || [])
        || JSON.stringify(contract.spec.deny_patterns) !== JSON.stringify(task.deny_patterns)
        || JSON.stringify(contract.spec.behavior_commands) !== JSON.stringify(task.behavior_commands)
        || JSON.stringify(contract.spec.qc_evidence) !== JSON.stringify(task.qc_evidence)
        || JSON.stringify(contract.spec.validation_commands) !== JSON.stringify(task.validation_commands)) {
        fail('DUAL_ISOLATED_AUTHORITY_STALE', 'Current task contract differs from completed private work');
    }
    if ((contract.spec.dependency_mode || 'none') !== (task.dependency_mode || 'none')) {
        fail('DUAL_ISOLATED_AUTHORITY_STALE', 'Dependency mode changed since the worker contract was prepared');
    }
    for (const [file, expected] of Object.entries(handoff.artifactHashes)) {
        const relative = `${handoff.artifactPath}/${file}`;
        validateTaskPath(workerRoot, relative);
        if (sha(fs.readFileSync(path.join(workerRoot, relative))) !== expected) {
            fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Worker evidence changed after handoff');
        }
    }
    if (result.resultSha256 !== record.result_sha256) {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Worker files changed after handoff');
    }
    return { taskId: task.task_id, ...handoff, handoffPath: record.handoff_path, handoffSha256: record.handoff_sha256 };
}

function readAuthorityHandoff(workspaceRoot, task, expected, { readOnly = false } = {}) {
    return readAuthorityHandoffWithResult(workspaceRoot, task, expected,
        collectTaskResult({ workspaceRoot, reference: task.isolatedWorkspace.reference, readOnly }));
}

async function readAuthorityHandoffAsync(workspaceRoot, task, expected, { onTick, signal } = {}) {
    return readAuthorityHandoffWithResult(workspaceRoot, task, expected,
        await collectTaskResultAsync({ workspaceRoot, reference: task.isolatedWorkspace.reference, onTick, signal }));
}

function tryReclaimOrphanedTaskLease({ authorityStore, taskId, lease, operationWriter }) {
    if (!lease || lease.status !== 'expired') return false;
    const current = authorityStore.derive();
    const task = current.tasks?.[taskId];
    if (!task) return false;
    if (task.isolatedHandoff || task.lastOutcome) return false;
    const execution = task.executions?.[lease.lease_id];
    if (!execution || !execution.controller_pid) return false;
    if (execution.controller_pid === process.pid || !confirmedDead(execution.controller_pid)) return false;

    const deadPids = new Set();
    deadPids.add(execution.controller_pid);

    const processes = Object.values(execution.processes || {});
    for (const child of processes) {
        if (child.state === 'pending') return false;
        if (child.state !== 'exited') {
            if (!child.pid || child.pid === process.pid || !confirmedDead(child.pid)) {
                return false;
            }
            if (!confirmedProcessGroupDead(child.pid)) {
                return false;
            }
            deadPids.add(child.pid);
        }
    }

    if (deadPids.has(process.pid)) return false;
    const confirmed_dead_pids = Array.from(deadPids);

    let lastSettledOp = null;
    let ops = [];
    try {
        ops = listOperations({ authorityStore, taskId, leaseId: lease.lease_id });
    } catch {
        ops = [];
    }
    for (const op of ops) {
        if (op.active && !op.settled) {
            operationWriter.settle({
                taskId,
                leaseId: lease.lease_id,
                operationId: op.operation_id,
                outcome: 'failed',
                orphan: true,
            });
            lastSettledOp = op;
        }
    }

    authorityStore.append({
        schema_version: 2,
        type: 'task.lease.recovered',
        task_id: taskId,
        lease_id: lease.lease_id,
        recovery_kind: 'daemon_reclaimed',
        confirmed_dead_pids,
        ...(lastSettledOp ? { operation_id: lastSettledOp.operation_id, operation_outcome: 'failed' } : {}),
    });

    return true;
}

async function executeIsolatedAuthorityTask(options) {
    const { workspaceRoot, authorityStore, taskId, expected, processRunner, agyCommand, agyPrefixArgs,
        operationWriter, setIntervalFn = setInterval, clearIntervalFn = clearInterval, leaseHeartbeatMs = 10000,
        sleepGuard = defaultSleepGuard } = options;
    if (!operationWriter || typeof operationWriter.begin !== 'function' || typeof operationWriter.settle !== 'function') {
        fail('DUAL_OPERATION_CAPABILITY_REQUIRED', 'Controller operation lifecycle writer is required');
    }
    let current = authorityStore.derive();
    if (!expected || fs.realpathSync.native(workspaceRoot) !== fs.realpathSync.native(current.workspaceRoot)
        || current.sessionId !== expected.sessionId || current.workspaceId !== expected.workspaceId
        || current.planRevision !== expected.planRevision
        || JSON.stringify(current.currentBaseline) !== JSON.stringify(expected.currentBaseline)) {
        fail('DUAL_ISOLATED_AUTHORITY_STALE', 'Caller lineage no longer matches authority');
    }
    let task = current.tasks[taskId];
    if (!task || task.owner !== 'agy' || task.execution_mode !== 'isolated' || task.state === 'TASK_VERIFIED') {
        fail('DUAL_ISOLATED_AUTHORITY_INVALID', 'Task is not an eligible isolated worker task');
    }
    if (current.sessionState !== 'EXECUTING') fail('DUAL_ISOLATED_AUTHORITY_INVALID', 'Session is not executing');
    if (options.signal?.aborted) fail('DUAL_PRIVATE_SETUP_ABORTED', 'Isolated worker execution was aborted');
    if (task.lastOutcome) {
        const recovery = resolveKillDiscussionRecovery(workspaceRoot, task);
        if (!recovery) return { taskId, ...task.lastOutcome };
        authorityStore.append({ schema_version: 2, type: 'task.execution.outcome.recovered', task_id: taskId,
            previous_attempt: task.lastOutcome.attempt, previous_status: task.lastOutcome.status,
            previous_code: task.lastOutcome.code, previous_summary: task.lastOutcome.summary,
            recovery_phase: recovery.recoveryPhase, recovery_error_code: recovery.recoveryErrorCode,
            recovered_at: new Date().toISOString() });
        current = authorityStore.derive();
        task = current.tasks[taskId];
    }
    const handoffGuard = () => {
        if (options.signal?.aborted) fail('DUAL_PRIVATE_SETUP_ABORTED', 'Isolated handoff collection was aborted');
    };
    if (task.isolatedHandoff) return readAuthorityHandoffAsync(workspaceRoot, task, current,
        { onTick: handoffGuard, signal: options.signal });
    const questions = unansweredQuestions(task);
    if (questions.length) return { taskId, status: 'NEEDS_CONTEXT', questions };
    const readiness = taskReadiness(current, taskId);
    if (readiness.status !== 'READY') return { taskId, ...readiness };
    // SPEC-UI-MODELS §4 (M3): a model change for this worker applies here, before the attempt takes its lease.
    if (options.bindingChanges && typeof options.bindingChanges.beforeWorkerAttempt === 'function') {
        const changed = await options.bindingChanges.beforeWorkerAttempt({ authorityStore, taskId });
        if (changed?.status === 'applied') {
            current = authorityStore.derive();
            task = current.tasks[taskId];
        }
    }
    const workerModel = resolveConfiguredWorkerModel(workspaceRoot, { model: task.model, worker: task.worker });
    const workerEffort = resolveConfiguredWorkerEffort(workspaceRoot, { effort: task.effort, worker: task.worker });
    const configurationError = workerConfigurationError(workerModel, workerEffort, resolveConfiguredWorkerRuntime(workspaceRoot, { worker: task.worker }));
    if (configurationError) fail('DUAL_WORKER_CONFIG_MISSING', configurationError);
    const cap = current.capability;
    const proven = workerCapability(cap?.details, task.worker);
    const workerBudget = roleBudget(workspaceRoot, 'worker');
    if (cap?.status !== 'PASSED' || !cap.checks?.some((check) => check.name === 'agy_cli_and_model' && check.status === 'PASSED')
        || !proven.version || !proven.model || workerModel !== proven.model) {
        fail('DUAL_ISOLATED_CAPABILITY_INVALID', 'Authority does not prove the routed worker capability');
    }
    const active = Object.values(current.leases).find((lease) => lease.task_id === taskId && lease.status !== 'released');
    if (active) {
        if (active.status === 'active') {
            return { taskId, status: 'AGY_IN_PROGRESS' };
        }
        if (active.status === 'expired') {
            const reclaimed = tryReclaimOrphanedTaskLease({ authorityStore, taskId, lease: active, operationWriter });
            if (!reclaimed) {
                return { taskId, status: 'NEEDS_LEASE_RECOVERY' };
            }
            current = authorityStore.derive();
            task = current.tasks[taskId];
        } else {
            return { taskId, status: 'NEEDS_LEASE_RECOVERY' };
        }
    }
    const lease = authorityStore.acquireLease(taskId, 'agy', { ttlMs: 120000 });
    // O4: no idle sleep while this lease is held (macOS caffeinate, best effort).
    const releaseSleepGuard = sleepGuard.acquire();
    const operationId = crypto.randomUUID();
    try {
        authorityStore.append({ schema_version: 2, type: 'task.execution.started', task_id: taskId,
            lease_id: lease.lease_id, controller_pid: process.pid });
        // The durable operation begins only after the AGY execution owner is
        // committed, so operation-lifecycle can verify the exact lease lineage.
        operationWriter.begin({ taskId, leaseId: lease.lease_id, operationId });
    } catch (error) {
        releaseSleepGuard();
        try { releaseSettledTaskLease({ authorityStore, taskId, leaseId: lease.lease_id, reason: 'isolated_operation_start_failed' }); }
        catch {}
        throw error;
    }
    const trackedSpawn = createTrackedSpawn({ authorityStore, taskId, leaseId: lease.lease_id });
    const attempt = task.isolatedWorkspace?.attempt || task.correction?.attempt || 1;
    let renewalError;
    let operationSettled = false;
    let executionError;
    let completionReason = 'isolated_awaiting_codex_qc';
    const timer = setIntervalFn(() => {
        try { authorityStore.renewLease(lease.lease_id, { ttlMs: 120000 }); } catch (error) { renewalError = error; }
    }, leaseHeartbeatMs);
    timer?.unref?.();
    const authorize = () => {
        if (renewalError) return false;
        const now = authorityStore.derive();
        const lineageAuthorized = now.sessionId === current.sessionId && now.planRevision === current.planRevision
            && now.sessionState === 'EXECUTING' && now.tasks[taskId]?.owner === 'agy'
            && JSON.stringify(now.currentBaseline) === JSON.stringify(current.currentBaseline)
            && taskContract(now.tasks[taskId]) === taskContract(task)
            && taskReadiness(now, taskId).status === 'READY'
            && now.leases[lease.lease_id]?.status === 'active';
        if (!lineageAuthorized) return false;
        try {
            assertOperationAuthorized({ authorityStore, taskId, leaseId: lease.lease_id, operationId });
            return true;
        } catch { return false; }
    };
    const assertAuthorizedWrite = () => {
        if (!authorize()) fail('DUAL_ISOLATED_UNAUTHORIZED', 'Current controller task authority is required');
        assertOperationAuthorized({ authorityStore, taskId, leaseId: lease.lease_id, operationId });
    };
    const settleActiveOperation = (outcome) => {
        assertAuthorizedWrite();
        const settled = operationWriter.settle({ taskId, leaseId: lease.lease_id, operationId, outcome });
        operationSettled = true;
        return settled;
    };
    try {
        const handoff = await runIsolatedTask({ coverageContext: () => ({ derived: authorityStore.derive() }), workspaceRoot, sessionId: current.sessionId, task,
            attempt, planRevision: current.planRevision, leaseId: lease.lease_id, operationId,
            discussion: options.discussion, signal: options.signal, spawnImpl: trackedSpawn,
            turnSafety: options.turnSafety ?? {}, onTurnNudge: options.onTurnNudge,
            // WAITING_RUNTIME (SPEC-SQUAD-P7 §6.1): probe every 10 min for up to 6 h by
            // default; the heartbeat above keeps this lease alive while it waits.
            ...(options.runtimeWait === false ? {} : { runtimeWait: {
                probeMs: options.runtimeWait?.probeMs ?? 10 * 60_000,
                maxWaitMs: options.runtimeWait?.maxWaitMs ?? 6 * 60 * 60_000,
                onWait({ runtime, kind, phase, waitUntil }) {
                    assertAuthorizedWrite();
                    authorityStore.append({ schema_version: 2, type: 'task.runtime.waiting', task_id: taskId,
                        lease_id: lease.lease_id, runtime, reason: kind, phase, wait_until: waitUntil });
                },
                onResume() {
                    assertAuthorizedWrite();
                    authorityStore.append({ schema_version: 2, type: 'task.runtime.resumed', task_id: taskId,
                        lease_id: lease.lease_id });
                },
            } }),
            // Worker role budget (SPEC-SQUAD-P5 §5): turn_minutes plus the usual 30 s process margin.
            ...(workerBudget.turnMs ? { timeoutMs: workerBudget.turnMs + 30_000 } : {}),
            capability: proven,
            // The user's messages to this worker reach it on its next phase (SPEC-SQUAD-P6 §4.3).
            userNotes: (phase) => takeNotes(authorityStore, { role: task.worker || 'worker-1', via: 'worker-turn', taskId, attempt, phase }),
            processRunner, agyCommand, agyPrefixArgs, authorize, reference: task.isolatedWorkspace?.reference, spawn: trackedSpawn,
            controllerReplies: (task.messages || []).filter((message) => message.kind === 'reply').map((message) => ({
                question: task.messages.find((question) => question.message_id === message.reply_to).body, answer: message.body,
            })),
            expectedQuestions: task.messages?.filter((message) => message.kind === 'question').map((message) => message.body),
            onDependenciesPrepared(reference) {
                if (authorityStore.derive().tasks[taskId].isolatedWorkspace.reference.workerDependencies) return;
                assertAuthorizedWrite();
                authorityStore.append({ schema_version: 2, type: 'task.dependencies.prepared', task_id: taskId,
                    lease_id: lease.lease_id, attempt, receipt_sha256: reference.receiptSha256 });
            },
            onPrepared(reference) {
                if (task.isolatedWorkspace) return;
                assertAuthorizedWrite();
                const { bindingPath, bindingSha256, workerBaselineSha256, workerContractSha256 } = reference;
                authorityStore.append({ schema_version: 2, type: 'task.workspace.prepared', task_id: taskId,
                    lease_id: lease.lease_id, attempt,
                    reference: { bindingPath, bindingSha256, workerBaselineSha256, workerContractSha256 } });
            },
        });
        if (handoff.status === 'NEEDS_CONTEXT') {
            completionReason = 'isolated_awaiting_context';
            assertAuthorizedWrite();
            authorityStore.append({ schema_version: 2, type: 'task.questions', task_id: taskId, lease_id: lease.lease_id,
                questions: handoff.questions.map((body, index) => ({
                    message_id: `q-${sha(`${taskId}:${attempt}:${index}:${body}`).slice(0, 60)}`, body,
                })) });
            return { taskId, status: 'NEEDS_CONTEXT', questions: unansweredQuestions(authorityStore.derive().tasks[taskId]) };
        }
        if (handoff.status !== 'AWAITING_CODEX_QC') fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Isolated worker needs controller correction');
        assertAuthorizedWrite();
        try { authorityStore.renewLease(lease.lease_id, { ttlMs: 120000 }); } catch {}
        try {
            assertAuthorizedWrite();
            authorityStore.append({ schema_version: 2, type: 'task.workspace.handoff', task_id: taskId,
                lease_id: lease.lease_id, attempt,
                handoff_path: handoff.handoffPath, handoff_sha256: handoff.handoffSha256,
                result_sha256: handoff.result.resultSha256 });
        } catch (error) {
            error.finalizationStage = 'outer_handoff';
            throw error;
        }
        return { taskId, ...handoff };
    } catch (error) {
        executionError = error;
        throw error;
    } finally {
        clearIntervalFn(timer);
        releaseSleepGuard();
        let cleanupError;
        try {
            const now = authorityStore.derive();
            const execution = now.tasks[taskId]?.executions?.[lease.lease_id];
            const outcome = executionError ? (isCancellation(executionError) ? 'cancelled' : 'failed') : 'completed';
            if (executionError && now.tasks[taskId] && now.leases[lease.lease_id]?.status === 'expired') {
                const failureCode = /^[A-Z0-9_]{1,128}$/.test(executionError.code || '')
                    ? executionError.code : 'DUAL_WORKER_EXECUTION_FAILED';
                const finalizationStage = ['unknown', 'post_worker_collection', 'outer_handoff'].includes(executionError.finalizationStage)
                    ? executionError.finalizationStage : 'unknown';
                // A host sleep can expire the lease under a live run. This
                // controller still owns the operation: once every tracked child
                // has exited it settles it, so the finalization releases the lease.
                const children = Object.values(execution?.processes || {});
                if (!operationSettled && quiescentByLedger(executionError, children)
                    && children.length > 0 && children.every((child) => child.state === 'exited')) {
                    try {
                        operationWriter.settle({ taskId, leaseId: lease.lease_id, operationId, outcome, owner: true });
                        operationSettled = true;
                    } catch {}
                }
                const finalization = authorityStore.recordFinalizationFailure({ taskId, leaseId: lease.lease_id,
                    attempt, code: failureCode, stage: finalizationStage });
                executionError.finalizationDiagnostic = { stage: finalizationStage, recovery: finalization.recovery,
                    operation_id: operationId, operation_outcome: outcome, settled: operationSettled };
            } else {
                if (!quiescentByLedger(executionError, Object.values(execution?.processes || {}))
                    || Object.values(execution?.processes || {}).some((child) => child.state !== 'exited')) {
                    fail('DUAL_OPERATION_CHILDREN_ACTIVE',
                        'Isolated operation cannot settle while tracked children are pending or live');
                }
                settleActiveOperation(outcome);
                const precondition = executionError?.category === 'PRECONDITION'
                    || ['DUAL_ISOLATED_DISCUSSION_FACTORY_REQUIRED', 'DUAL_DISCUSSION_REQUIRED'].includes(executionError?.code);
                if (outcome === 'failed' && executionError && !precondition && now.tasks[taskId]) {
                    // A coverage failure in the worker's own artifact is recorded as such, so
                    // the controller can classify it and grant a bounded correction (P7f dual-11).
                    const workerArtifact = executionError.code === 'SPEC_COVERAGE_REQUIRED' && executionError.details?.worker_artifact;
                    const failureCode = workerArtifact === 'decision_log' ? 'DUAL_DECISION_LOG_INVALID'
                        : workerArtifact === 'coverage_review' ? 'DUAL_COVERAGE_REVIEW_INVALID'
                            : isSeedFailure(executionError) ? 'DUAL_DISCUSSION_SEED_FAILED'
                                : /^[A-Z0-9_]{1,128}$/.test(executionError.code || '') ? executionError.code : 'DUAL_WORKER_EXECUTION_FAILED';
                    recordTaskOutcome({ authorityStore, taskId, leaseId: lease.lease_id, status: 'FAILED', code: failureCode,
                        summary: /^DUAL_PRIVATE_SETUP_/.test(executionError.code || '') || executionError.code === 'DUAL_ISOLATED_PROJECT_UNSAFE'
                            ? 'Preparation stopped before model invocation; inspect dependency policy and isolated arguments before bounded correction.'
                            : executionError.code === 'DUAL_TURN_STALLED'
                                ? 'STALLED: turn watchdog stopped the worker; inspect preserved attempt artifacts before explicit correction.'
                                : `Worker stopped${failureCause(executionError)}; inspect preserved attempt artifacts before a bounded correction.` });
                }
                const released = releaseSettledTaskLease({ authorityStore, taskId, leaseId: lease.lease_id,
                    reason: executionError?.code ? `isolated_${outcome}:${executionError.code}`
                        : completionReason });
                if (released !== true) fail('DUAL_OPERATION_SETTLEMENT_UNPROVEN',
                    'Isolated operation settled but its AGY lease release was not proven');
            }
        } catch (error) {
            cleanupError = error;
        }
        if (cleanupError) {
            if (executionError) {
                const recordedFinalization = authorityStore.derive().tasks[taskId]?.finalization;
                executionError.finalizationDiagnostic = { stage: executionError.finalizationDiagnostic?.stage
                    || recordedFinalization?.stage || 'unknown',
                    recovery: executionError.finalizationDiagnostic?.recovery
                        || recordedFinalization?.recovery || 'NEEDS_OPERATION_SETTLEMENT', operation_id: operationId,
                    operation_outcome: isCancellation(executionError) ? 'cancelled' : 'failed', settled: operationSettled };
                executionError.finalizationCleanupCode = /^[A-Z0-9_]{1,128}$/.test(cleanupError.code || '')
                    ? cleanupError.code : 'DUAL_OPERATION_SETTLEMENT_UNPROVEN';
            } else throw cleanupError;
        }
    }
}

module.exports = { quiescentByLedger, failureCause, isSeedFailure, isKillCausedExecutionOutcome, resolveKillDiscussionRecovery, tryReclaimOrphanedTaskLease, executeIsolatedAuthorityTask, readAuthorityHandoff, readAuthorityHandoffAsync };
