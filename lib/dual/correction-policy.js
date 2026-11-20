'use strict';

const crypto = require('node:crypto');

function fail(code, message) { const error = new Error(message); error.code = code; throw error; }
const attemptOf = (task) => task.isolatedWorkspace?.attempt || task.correction?.attempt || task.attempt || 1;
function canonical(value) {
    if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`;
    if (value && typeof value === 'object') return `{${Object.keys(value).sort()
        .filter((key) => value[key] !== undefined).map((key) => `${JSON.stringify(key)}:${canonical(value[key])}`).join(',')}}`;
    return JSON.stringify(value);
}

function latestExecutionLaunchedNothing(task) {
    const executions = Object.values(task.executions || {});
    if (!executions.length || executions.some((execution) => !Number.isInteger(execution?.started_sequence))) return false;
    const latest = executions.reduce((a, b) => (b.started_sequence > a.started_sequence ? b : a));
    return Object.keys(latest.processes || {}).length === 0;
}

function latestExecutionRecovered(task) {
    const executions = Object.values(task.executions || {});
    if (!executions.length || executions.some((execution) => !Number.isInteger(execution?.started_sequence))) return false;
    return executions.reduce((a, b) => (b.started_sequence > a.started_sequence ? b : a)).recovered === true;
}

// Only facts already recorded by the controller can establish a free recovery.
// A limit, an arbitrary worker reason, or an unsettled finalization proves none.
function classifyFailure(task) {
    const code = task.lastOutcome?.code;
    if (code === 'DUAL_WORKER_REVIEW_NEEDS_FIX') return { category: 'worker', phase: 'worker_review' };
    if (code === 'RESULT_MALFORMED' || code === 'DUAL_DECISION_LOG_INVALID') return { category: 'worker', phase: 'worker_result' };
    // worker_result: the recorded classification enum has no review phase.
    // Chunk reviews that contradict each other are the reviewer's output, not the harness.
    if (code === 'DUAL_COVERAGE_REVIEW_INVALID' || code === 'REVIEW_COVERAGE_CONTRADICTORY') return { category: 'worker', phase: 'worker_result' };
    if (['DUAL_QC_VALIDATION_FAILED', 'DUAL_QC_WORKSPACE_MUTATION', 'DUAL_QC_BEHAVIOR_FAILED',
        'DUAL_QC_EVIDENCE_FAILED', 'DUAL_CONTROLLER_REVIEW_REJECTED',
        'DUAL_ACCEPTANCE_PREINTEGRATION_FAILED'].includes(code)) return { category: 'worker', phase: 'controller_qc' };
    // The write fence refuses at the launch boundary, before any worker CLI
    // runs. When the latest execution recorded no process at all, the cause is
    // the host or harness, not the worker (DemoOm 2026-11-12). A harness
    // recovery still needs a single-use grant within the finite policy.
    if (code === 'DUAL_WORKER_WRITE_FENCE_UNAVAILABLE' && latestExecutionLaunchedNothing(task)) {
        return { category: 'harness', phase: 'worker_launch' };
    }
    // A discussion seed that failed outright (rate limit, auth, CLI exit) never
    // started worker work (omni-p8-test b9269199).
    if (code === 'DUAL_DISCUSSION_SEED_FAILED') return { category: 'harness', phase: 'worker_launch' };
    // A discussion question that expired in the daemon queue, even after one
    // fresh retry, is harness delay; the worker's reply was never judged.
    if (code === 'DUAL_DISCUSSION_MESSAGE_EXPIRED') return { category: 'harness', phase: 'worker_launch' };
    // A worker turn the adapter timed out twice (one reconciled retry) never delivered
    // a result to judge; the run settled on ledger evidence of every child's exit.
    if (code === 'OUTCOME_UNKNOWN' && task.finalization?.settled !== false) return { category: 'harness', phase: 'worker_launch' };
    // LIMIT_EXCEEDED alone stays unknown (a worker output can exceed a ceiling), but
    // omni's own review budget refusal is never the worker's (omni-p8-test 9daa0c14).
    if (code === 'LIMIT_EXCEEDED' && /Review fixed overhead leaves no chunk byte budget/.test(task.lastOutcome?.summary || '')) {
        return { category: 'harness', phase: 'worker_launch' };
    }
    // A finalization record exists only when the lease expired under the run.
    // An authority refusal then means the host (sleep) took the lease away,
    // not that the worker misbehaved (omni-p8-test 2026-11-13).
    // It still needs settlement proof: a settled finalization, or the lease
    // recovered on a settled operation.
    if (task.lastOutcome && task.finalization
        && (task.finalization.settled === true || latestExecutionRecovered(task))
        && ['CAPABILITY_BLOCKED', 'AUTHORITY_STALE', 'DUAL_ISOLATED_UNAUTHORIZED'].includes(code)) {
        return { category: 'harness', phase: 'lease_lost' };
    }
    // O7: the turn watchdog stopping a run whose lease expired under it is the
    // same host loss seen from the clock (omni-p8-test 9daa0c14: the battery
    // ran out mid-review, the host hibernated 7.5 h, and the stall at wake was
    // unclassified). It needs the same settlement proof.
    if (task.lastOutcome && task.finalization
        && (task.finalization.settled === true || latestExecutionRecovered(task))
        && ['DUAL_TURN_STALLED', 'DUAL_NO_WRITE_PROGRESS'].includes(code)) {
        return { category: 'harness', phase: 'lease_lost' };
    }
    if (task.lastOutcome && task.finalization?.settled === true
        && ['outer_handoff', 'post_worker_collection'].includes(task.finalization.stage)) {
        return { category: 'harness', phase: task.finalization.stage };
    }
    return { category: 'unknown', phase: 'unclassified' };
}

function failureEvidence(task, { sessionId, planRevision }) {
    return crypto.createHash('sha256').update(canonical({ session_id: sessionId, plan_revision: planRevision,
        task_id: task.task_id, ...(task.revision_id ? { revision_id: task.revision_id, contract_sha256: task.contract_sha256 } : {}), outcome: task.lastOutcome || null, finalization: task.finalization || null,
        binding_sha256: task.isolatedWorkspace?.reference.bindingSha256 || null })).digest('hex');
}

// O8: a reopen starts a fresh series after its base attempt; earlier corrections
// stay in history but no longer count, and the user-directed one never counts.
function seriesBase(task) { return task.reopen?.base_attempt || 0; }
function seriesAttempt(task, attempt) { return attempt - seriesBase(task); }
function pendingReopen(task, expectedAttempt) {
    return Boolean(task.reopen && !task.reopen.consumed && task.reopen.base_attempt === expectedAttempt);
}

function recoveryUsage(task) {
    const corrections = [...(task.previousAttempts || []).map((item) => item.correction), task.correction]
        .filter((item) => item && item.budget_class !== 'user' && (!task.reopen || item.attempt > seriesBase(task)));
    const harness = corrections.filter((item) => item.budget_class === 'harness').length;
    // Old events have no classification. Charging them conservatively never creates credits.
    return { worker: corrections.length - harness, harness, total: corrections.length };
}

function validPolicy(policy) {
    return policy?.policy_version === 1 && policy.worker_limit === 2
        && Number.isSafeInteger(policy.harness_limit) && policy.harness_limit >= 0 && policy.harness_limit <= 100
        && Number.isSafeInteger(policy.total_limit) && policy.total_limit >= 1 && policy.total_limit <= 102;
}

function authorizeCorrection(task, { expectedAttempt, grantId, sessionId, planRevision } = {}) {
    if (!task.lastOutcome || attemptOf(task) !== expectedAttempt || task.lastOutcome.attempt !== expectedAttempt) {
        fail('DUAL_CORRECTION_LIMIT', 'A matching failed attempt is required');
    }
    // O8: the person's reopen authorizes exactly one correction, whatever the cause.
    if (pendingReopen(task, expectedAttempt) && !grantId) return { budget_class: 'user' };
    const usage = recoveryUsage(task);
    const policy = task.recoveryPolicy;
    if (task.revision_id && (policy?.worker_limit !== 2 || policy?.harness_limit !== 1 || policy?.total_limit !== 3)) {
        fail('DUAL_CORRECTION_POLICY_REQUIRED', 'Candidate recovery policy is fixed at worker 2, harness 1, total 3');
    }
    const classification = classifyFailure(task);
    if (classification.category === 'unknown') {
        fail('DUAL_CORRECTION_CLASSIFICATION_REQUIRED', 'Failure cause is unknown; inspect controller evidence and classify before correction');
    }
    if (!policy) {
        if (grantId || classification.category === 'harness') fail('DUAL_CORRECTION_POLICY_REQUIRED', 'Configure a finite harness and total recovery policy first');
        if (seriesAttempt(task, expectedAttempt) >= 3 || usage.worker >= 2) fail('DUAL_CORRECTION_LIMIT', 'Worker correction budget exhausted');
        return { budget_class: 'worker' };
    }
    if (!validPolicy(policy)) fail('DUAL_CORRECTION_POLICY_REQUIRED', 'Configure explicit finite harness and total recovery limits');
    const recorded = task.failureClassification;
    if (!recorded || recorded.attempt !== expectedAttempt || recorded.category !== classification.category
        || recorded.phase !== classification.phase
        || sessionId !== undefined && recorded.failure_sha256 !== failureEvidence(task, { sessionId, planRevision })) {
        fail('DUAL_CORRECTION_CLASSIFICATION_REQUIRED', 'Record a classification bound to current controller failure evidence');
    }
    if (usage.total >= policy.total_limit) fail('DUAL_CORRECTION_LIMIT', 'Total recovery budget exhausted');
    if (classification.category === 'worker') {
        if (grantId) fail('DUAL_CORRECTION_GRANT_INVALID', 'Harness grants cannot authorize worker corrections');
        if (usage.worker >= policy.worker_limit) fail('DUAL_CORRECTION_LIMIT', 'Worker correction budget exhausted');
        return { budget_class: 'worker', failure_sha256: recorded.failure_sha256, policy_version: 1 };
    }
    const grant = (task.recoveryGrants || []).find((item) => item.grant_id === grantId);
    if (!grant || grant.consumed || grant.attempt !== expectedAttempt + 1
        || grant.failure_sha256 !== recorded.failure_sha256 || grant.policy_version !== policy.policy_version) {
        fail('DUAL_CORRECTION_GRANT_INVALID', 'A current single-use recovery grant bound to this failure and next attempt is required');
    }
    if (usage.harness >= policy.harness_limit) fail('DUAL_CORRECTION_LIMIT', 'Harness recovery budget exhausted');
    return { budget_class: 'harness', failure_sha256: recorded.failure_sha256, grant_id: grantId, policy_version: 1 };
}

function reduceRecoveryEvent(task, event, context) {
    if (!task || !['PLANNED', 'EXECUTING'].includes(context.sessionState) || task.owner !== 'agy'
        || task.execution_mode !== 'isolated' || task.state === 'TASK_VERIFIED'
        || event.session_id !== context.sessionId || event.plan_revision !== context.planRevision || event.task_id !== task.task_id
        || Object.values(context.leases).some((lease) => lease.task_id === task.task_id && !lease.released_at)
        || Object.values(context.gates).some((gate) => gate.task_id === task.task_id && gate.details?.integration_receipt)) {
        fail('DUAL_CORRECTION_STALE', 'Recovery requires the current released unintegrated task and matching lineage');
    }
    if (event.type === 'task.recovery.policy') {
        if (!validPolicy(event) || task.recoveryPolicy) fail('DUAL_CORRECTION_POLICY_REQUIRED', 'Recovery policy must be finite, explicit and immutable; worker limit is two');
        task.recoveryPolicy = { policy_version: 1, worker_limit: 2, harness_limit: event.harness_limit, total_limit: event.total_limit };
        return;
    }
    if (event.type === 'task.recovery.reopened') {
        if (context.sessionState !== 'EXECUTING' || !task.lastOutcome || task.lastOutcome.attempt !== attemptOf(task)
            || event.base_attempt !== attemptOf(task) || pendingReopen(task, event.base_attempt)) {
            fail('DUAL_CORRECTION_STALE', 'Reopen requires the current failed, released attempt of an executing session');
        }
        task.reopen = { base_attempt: event.base_attempt, reason: event.reason, consumed: false };
        return;
    }
    if (!validPolicy(task.recoveryPolicy)) fail('DUAL_CORRECTION_POLICY_REQUIRED', 'Configure finite harness and total recovery bounds first');
    if (context.sessionState !== 'EXECUTING' || !task.lastOutcome || task.lastOutcome.attempt !== attemptOf(task)) {
        fail('DUAL_CORRECTION_CLASSIFICATION_REQUIRED', 'A current failed attempt with controller evidence is required');
    }
    const digest = failureEvidence(task, context);
    if (event.type === 'task.failure.classified') {
        const derivedClass = classifyFailure(task);
        // A recorded 'unknown' grants nothing, so it stays valid when a later
        // harness version can classify the same evidence more precisely; a
        // newer classification event then supersedes it.
        const conservative = event.category === 'unknown' && event.phase === 'unclassified';
        const classified = conservative ? { category: 'unknown', phase: 'unclassified' } : derivedClass;
        if (event.attempt !== attemptOf(task) || event.failure_sha256 !== digest || event.policy_version !== 1
            || event.category !== classified.category || event.phase !== classified.phase
            || typeof event.harness_version !== 'string' || !event.harness_version.trim()) {
            fail('DUAL_CORRECTION_CLASSIFICATION_REQUIRED', 'Classification must match recorded daemon evidence, phase and version');
        }
        task.failureClassification = { attempt: event.attempt, failure_sha256: digest, ...classified,
            harness_version: event.harness_version, policy_version: 1 };
        return;
    }
    if (event.type === 'task.recovery.granted') {
        const classified = task.failureClassification;
        if (!classified || classified.category !== 'harness' || classified.failure_sha256 !== digest
            || classifyFailure(task).category !== 'harness') {
            fail('DUAL_CORRECTION_CLASSIFICATION_REQUIRED', 'Only a proven harness failure can receive recovery authority');
        }
        const usage = recoveryUsage(task);
        if (event.attempt !== attemptOf(task) + 1 || event.failure_sha256 !== digest || event.policy_version !== 1
            || typeof event.grant_id !== 'string' || !event.grant_id
            || (task.recoveryGrants || []).some((grant) => grant.grant_id === event.grant_id || grant.failure_sha256 === digest)) {
            fail('DUAL_CORRECTION_GRANT_INVALID', 'Recovery grants bind one failure, next attempt and policy, and cannot be reused');
        }
        if (usage.harness >= task.recoveryPolicy.harness_limit || usage.total >= task.recoveryPolicy.total_limit) {
            fail('DUAL_CORRECTION_LIMIT', 'Finite harness or total recovery budget exhausted');
        }
        task.recoveryGrants ||= [];
        task.recoveryGrants.push({ grant_id: event.grant_id, attempt: event.attempt, failure_sha256: digest,
            policy_version: 1, consumed: false });
        return;
    }
    fail('DUAL_CORRECTION_INVALID', 'Unknown recovery event');
}

function applyCorrectionBudget(task, event, context) {
    // Historical journals lack classification metadata. Replay keeps the old
    // finite worker charge; new requests still pass authorizeCorrection first.
    if (!task.recoveryPolicy && ['budget_class', 'failure_sha256', 'grant_id', 'policy_version'].every((field) => event[field] === undefined)) {
        if (seriesAttempt(task, event.previous_attempt) >= 3 || recoveryUsage(task).worker >= 2) fail('DUAL_CORRECTION_LIMIT', 'Legacy worker correction budget exhausted');
        return { budget_class: 'worker' };
    }
    const authorized = authorizeCorrection(task, { expectedAttempt: event.previous_attempt, grantId: event.grant_id, ...context });
    if (task.recoveryPolicy || event.budget_class !== undefined || event.grant_id !== undefined) {
        for (const field of ['budget_class', 'failure_sha256', 'grant_id', 'policy_version']) {
            if (event[field] !== authorized[field]) fail('DUAL_CORRECTION_GRANT_INVALID', 'Correction budget metadata does not match current authority');
        }
    }
    if (authorized.grant_id) task.recoveryGrants.find((grant) => grant.grant_id === authorized.grant_id).consumed = true;
    if (authorized.budget_class === 'user') task.reopen.consumed = true;
    return authorized;
}

// Whether a correction would be refused for budget, so next_action can hand the
// task to the person (who may reopen it) instead of asking for a refused correction.
function correctionExhausted(task) {
    const attempt = attemptOf(task);
    if (pendingReopen(task, attempt)) return false;
    const usage = recoveryUsage(task);
    const policy = task.recoveryPolicy;
    const category = classifyFailure(task).category;
    if (!policy) return category !== 'harness' && (seriesAttempt(task, attempt) >= 3 || usage.worker >= 2);
    if (usage.total >= policy.total_limit) return true;
    if (category === 'worker') return usage.worker >= policy.worker_limit;
    if (category === 'harness') return usage.harness >= policy.harness_limit;
    return false;
}

module.exports = { correctionExhausted, pendingReopen, seriesAttempt, classifyFailure, failureEvidence, recoveryUsage, authorizeCorrection, reduceRecoveryEvent, applyCorrectionBudget };
