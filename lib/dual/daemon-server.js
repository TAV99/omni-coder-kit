'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { setImmediate } = require('node:timers');
const { CoverageStore } = require('./spec-coverage');
const { inspectRuntimeCoverage, assertRuntimeCoverage, assertRuntimeDecisionLog, assertRuntimeCoverageReview } = require('./coverage-runtime');
const { exactExternalOperation } = require('./external-operations');
const { validateTaskPath, readTaskBinding } = require('./task-workspace');
const { ValidationCommandSchema, TaskHandoffRejectionInputSchema, normalizePlanOwner } = require('./contracts');
const { rejectTaskHandoff } = require('./handoff-rejection');
const { reviewerConfig, needsReview, reviewApproved, reviewBudgetExhausted, runReviewerQc, settleReviewVerdict } = require('./reviewer-qc');
const { buildValidatorEnv, redactArgv, redactDiagnostic } = require('./validator-security');
const { parseDiscussionEnv } = require('./discussion/env-flag');
const { logDaemonDiagnostic, installDaemonFatalDiagnostics } = require('./daemon-diagnostics');
const { createBindingCoordinator } = require('./binding-coordinator');

// Install only for the executable; library consumers retain their own fatal policy.
if (require.main?.filename?.endsWith(`${path.sep}bin${path.sep}omni-daemon.js`)) {
    installDaemonFatalDiagnostics();
}

const {
    acquireDaemonLock,
    computeWorkspaceId,
    getRuntimeDir,
    DualDaemonLockError,
} = require('./daemon-lock');

const {
    normalizeBaselineCorrelation,
    validateEventSequence,
    validatePhaseArtifactHashes,
    parseContract,
    ContextSchema,
    SpecSchema,
    RouteSchema,
    EvidenceSchema,
    ReviewSchema,
    EventSchema,
    QcEvidenceSchema,
    QualityEvidenceSchema,
    UiEvidenceSchema,
} = require('./contracts');

const {
    normalizeRepoPath,
    resolveWorkspace,
} = require('./workspace');

const {
    runCapabilityPreflight,
    validateCapabilityResult,
    getRetryableCapabilityPreflightCode,
} = require('./capability-preflight');

const {
    computeSnapshotManifestFingerprint,
} = require('./baseline-snapshot');

const {
    createConfiguredSnapshotBaseline,
} = require('./snapshot-policy');

const {
    writeInitialSnapshot,
    readInitialSnapshot,
    writeAcceptedSnapshot,
    readAcceptedSnapshot,
    buildReceiptObject,
    computeReceiptSha256,
} = require('./snapshot-store');

const {
    detectBaselineBackend,
    createGitBaseline,
} = require('./baseline');

const {
    createOrchestratorAdapter,
} = require('./orchestrator-adapter');
const { createDiscussionHost } = require('./discussion/host-resolver');
const { workerSlotAdapter, workerSlotSeed } = require('./discussion/worker-slot');
const { orchestratorSlotAdapter, orchestratorSlotSeed } = require('./discussion/orchestrator-slot');
const { DualApprovalGateError, awaitingGate, decideGate, requirePhaseApproval, howToApprove } = require('./approval-gates');
const { postMessage, unreadFor, ackMessages } = require('./inbox');
const { currentBuildId } = require('./daemon-freshness');
const { assertOperationAuthorized } = require('./operation-lifecycle');
const { computeEventHash } = require('./authority-store');
const { completeIsolatedTask } = require('./isolated-qc');
const { orderedTasks } = require('./task-scheduler');
const {
    validateAcceptancePolicy,
    hashAcceptancePolicy,
    ReviewSubmissionSchema,
    createReviewAttestation,
    reviewAttestationEvidence,
    evaluateAttestedReview,
    evaluateSessionAcceptance,
} = require('./acceptance-policy');
const { postTaskMessage } = require('./task-messages');
const { continuationCheckpoint, dispatchState, contextUndelivered } = require('./task-continuation');
const { requestTaskCorrection, configureTaskRecovery, classifyTaskFailure, grantTaskRecovery, reopenTaskRecovery } = require('./task-correction');
const { recoverTaskLease } = require('./task-processes');

const {
    evaluateMandatoryGates,
    evaluateQualityCompletion,
    createQualityLedger,
} = require('./quality-ledger');
const { buildQualityPlan, deriveQualityExecutionId, verifyQualityExecutionArtifact, runBoundedCommandAsync, qualityValidationCommands, registeredCommandId } = require('./quality-runner');
const { createValidatorLifecycleWriter } = require('./validator-lifecycle-writer');

const {
    recordUiEvidence,
} = require('./ui-gate');

const {
    captureDiffFingerprint,
    listUntrackedFiles,
    DEFAULT_RUNTIME_PATHS,
} = require('./scope-guard');
const { execGit } = require('./workspace');

const {
    resolveConfiguredWorkerModel,
    resolveConfiguredWorkerEffort,
    resolveConfiguredWorkerRuntime,
    resolveConfiguredOrchestrator,
    boundWorker,
    workerConfigurationError,
} = require('./agy-model');

const {
    evaluateSetupReadiness,
} = require('./setup-command');

class DualDaemonServerError extends Error {
    constructor(code, message, details = {}) {
        super(message);
        this.name = 'DualDaemonServerError';
        this.code = code;
        this.details = details;
    }
}

function digestEqual(expected, actual) {
    if (typeof expected !== 'string' || typeof actual !== 'string'
        || !/^[0-9a-f]{64}$/.test(expected) || !/^[0-9a-f]{64}$/.test(actual)) return false;
    const left = Buffer.from(expected, 'hex');
    const right = Buffer.from(actual, 'hex');
    return left.length === right.length && crypto.timingSafeEqual(left, right);
}

const CANONICAL_UI_GATE_ID = 'responsive_visual_qa';
const LEGACY_UI_FALLBACK = Object.freeze({
    required: true,
    viewport_widths: Object.freeze([390, 768, 1024, 1440]),
    reduced_motion_required: true,
});

function sameOrderedValues(left, right) {
    return Array.isArray(left) && Array.isArray(right)
        && left.length === right.length
        && left.every((value, index) => value === right[index]);
}

function sha256Json(value, cryptoImpl = crypto) {
    return cryptoImpl.createHash('sha256').update(JSON.stringify(value)).digest('hex');
}

function stableJsonValue(value) {
    if (Array.isArray(value)) return value.map(stableJsonValue);
    if (!value || typeof value !== 'object') return value;
    return Object.fromEntries(Object.keys(value).sort().map((key) => [key, stableJsonValue(value[key])]));
}

function sameJsonValue(left, right) {
    return JSON.stringify(stableJsonValue(left)) === JSON.stringify(stableJsonValue(right));
}

const QUALITY_EXECUTION_BINDING_FIELDS = Object.freeze([
    'execution_id', 'artifact_sha256', 'policy_sha256', 'diff_fingerprint', 'cycle_index',
    'attempt', 'total_tasks', 'completed_task_ids', 'session_id', 'workspace_id',
    'plan_revision', 'expected_baseline',
]);
const QUALITY_EXECUTION_ATTEMPT_IDENTITY_FIELDS = Object.freeze([
    'policy_sha256', 'diff_fingerprint', 'cycle_index', 'attempt', 'session_id',
    'workspace_id', 'plan_revision', 'expected_baseline',
]);

function sameQualityExecutionBinding(left, right) {
    return QUALITY_EXECUTION_BINDING_FIELDS.every((field) => sameJsonValue(left?.[field], right?.[field]));
}

function sameQualityExecutionAttemptIdentity(left, right) {
    return QUALITY_EXECUTION_ATTEMPT_IDENTITY_FIELDS.every((field) => sameJsonValue(left?.[field], right?.[field]));
}

function qualityExecutionBinding(expected, executionId, artifactSha256) {
    return {
        execution_id: executionId,
        artifact_sha256: artifactSha256,
        policy_sha256: expected.policySha256,
        diff_fingerprint: expected.diffFingerprint,
        cycle_index: expected.cycleIndex,
        attempt: expected.attempt,
        total_tasks: expected.totalTasks,
        completed_task_ids: [...expected.completedTaskIds],
        session_id: expected.sessionId,
        workspace_id: expected.workspaceId,
        plan_revision: expected.planRevision,
        expected_baseline: expected.baseline,
    };
}

function appendQualityExecutionAttestation(authorityStore, binding) {
    const current = authorityStore.derive();
    const existing = current.qualityExecutions?.[binding.execution_id];
    if (existing) {
        if (!sameQualityExecutionBinding(existing, binding)) {
            throw new DualDaemonServerError('DUAL_QUALITY_ATTESTATION_INVALID',
                'Durable quality execution attestation conflicts with the current execution identity');
        }
        return existing;
    }
    const ack = authorityStore.append({
        schema_version: 2,
        type: 'quality.execution.attested',
        // Supply these identity fields explicitly so append cannot bind a
        // delayed execution to a newer session, revision, or baseline.
        workspace_id: binding.workspace_id,
        session_id: binding.session_id,
        plan_revision: binding.plan_revision,
        expected_baseline: binding.expected_baseline,
        execution_id: binding.execution_id,
        artifact_sha256: binding.artifact_sha256,
        policy_sha256: binding.policy_sha256,
        diff_fingerprint: binding.diff_fingerprint,
        cycle_index: binding.cycle_index,
        attempt: binding.attempt,
        total_tasks: binding.total_tasks,
        completed_task_ids: binding.completed_task_ids,
    });
    if (ack.type !== 'quality.execution.attested' || !sameQualityExecutionBinding(ack, binding)) {
        throw new DualDaemonServerError('DUAL_QUALITY_ATTESTATION_INVALID',
            'Authority store did not durably acknowledge the complete quality execution attestation');
    }
    return ack;
}

function verifyTrustedUiArtifacts({ authorityDir, artifactPaths, expectedHashes, fsImpl = fs, cryptoImpl = crypto }) {
    if (!Array.isArray(artifactPaths) || artifactPaths.length !== expectedHashes.length || artifactPaths.length === 0) {
        throw new DualDaemonServerError('DUAL_UI_ATTESTATION_INVALID', 'Trusted UI adapter must return one artifact path for every artifact hash');
    }
    const uiRoot = path.join(authorityDir, 'ui');
    let canonicalUiRoot;
    try {
        canonicalUiRoot = fsImpl.realpathSync?.native ? fsImpl.realpathSync.native(uiRoot) : fsImpl.realpathSync(uiRoot);
    } catch (cause) {
        throw new DualDaemonServerError('DUAL_UI_ATTESTATION_INVALID', 'Trusted UI artifact directory is unavailable', { cause });
    }
    const hashes = artifactPaths.map((artifactPath, index) => {
        if (typeof artifactPath !== 'string' || artifactPath.trim() === '') {
            throw new DualDaemonServerError('DUAL_UI_ATTESTATION_INVALID', 'Trusted UI artifact path must be a non-empty string');
        }
        const target = path.isAbsolute(artifactPath) ? path.normalize(artifactPath) : path.resolve(authorityDir, artifactPath);
        let canonicalTarget;
        let stat;
        let bytes;
        try {
            canonicalTarget = fsImpl.realpathSync?.native ? fsImpl.realpathSync.native(target) : fsImpl.realpathSync(target);
            const relative = path.relative(canonicalUiRoot, canonicalTarget);
            if (relative === '..' || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) throw new Error('path escapes run-owned UI directory');
            stat = fsImpl.lstatSync(canonicalTarget);
            if (!stat.isFile() || stat.isSymbolicLink() || stat.size <= 0 || stat.size > 25 * 1024 * 1024) throw new Error('artifact must be a bounded regular file');
            bytes = fsImpl.readFileSync(canonicalTarget);
        } catch (cause) {
            throw new DualDaemonServerError('DUAL_UI_ATTESTATION_INVALID', `Trusted UI artifact ${index + 1} is invalid`, { cause });
        }
        return cryptoImpl.createHash('sha256').update(bytes).digest('hex');
    });
    if (!sameOrderedValues(hashes, expectedHashes)) {
        throw new DualDaemonServerError('DUAL_UI_ARTIFACT_HASH_MISMATCH', 'Server-side UI artifact hashes do not match adapter evidence');
    }
    return hashes;
}

function persistedUiRequirement(derived) {
    const policy = derived.plan?.acceptance_policy || derived.plan?.acceptancePolicy;
    if (policy && !policy.ui) {
        return {
            policy,
            policySha256: hashAcceptancePolicy(policy),
            requirement: {
                gate_id: CANONICAL_UI_GATE_ID,
                required: false,
                viewport_widths: [...LEGACY_UI_FALLBACK.viewport_widths],
                reduced_motion_required: true,
            },
            legacyFallback: false,
        };
    }
    const ui = policy?.ui || LEGACY_UI_FALLBACK;
    return {
        policy,
        policySha256: policy ? hashAcceptancePolicy(policy) : null,
        requirement: {
            gate_id: CANONICAL_UI_GATE_ID,
            required: ui.required,
            viewport_widths: [...ui.viewport_widths],
            reduced_motion_required: ui.reduced_motion_required,
        },
        legacyFallback: !policy,
    };
}

function captureCorrectionState(repoRoot, baseCommit) {
    const tracked = execGit(['diff', '--name-only', '-z', baseCommit, '--', '.'], { cwd: repoRoot, encoding: null })
        .toString('utf8').split('\0').filter(Boolean);
    const untracked = listUntrackedFiles({ repoRoot, excludedPaths: ['.omni'] });
    const excluded = ['.omni', ...DEFAULT_RUNTIME_PATHS].map((item) => String(item).replace(/\\/g, '/').replace(/\/+$/, ''));
    const isExcluded = (file) => excluded.some((prefix) => file === prefix || file.startsWith(`${prefix}/`));
    const files = [...new Set([...tracked, ...untracked].map((file) => file.replace(/\\/g, '/')).filter((file) => !isExcluded(file)))].sort();
    const entries = {};
    for (const file of files) {
        const normalized = normalizeRepoPath(repoRoot, file);
        const target = path.join(repoRoot, ...normalized.split('/'));
        try {
            const stat = fs.lstatSync(target);
            if (!stat.isFile() || stat.isSymbolicLink()) throw new Error('non-regular file');
            const bytes = fs.readFileSync(target);
            entries[normalized] = { sha256: crypto.createHash('sha256').update(bytes).digest('hex'), mode: stat.mode & 0o777 };
        } catch (error) {
            if (error.code === 'ENOENT') entries[normalized] = null;
            else throw new DualDaemonServerError('DUAL_DIFF_FAILED', `Unable to capture correction state for ${normalized}`);
        }
    }
    const canonical = JSON.stringify(Object.fromEntries(Object.entries(entries).sort(([a], [b]) => a.localeCompare(b))));
    return {
        files,
        entries,
        state_sha256: crypto.createHash('sha256').update(canonical).digest('hex'),
        diff_fingerprint: captureDiffFingerprint({ repoRoot, baseCommit, excludedPaths: ['.omni'] }).patchSha256,
    };
}

function planTaskOwner(task) {
    const risk = (task.risk || '').toLowerCase();
    const complexity = (task.complexity || '').toLowerCase();
    const category = (task.category || '').toLowerCase();
    const allowedFiles = task.allowed_files || [];
    // Role names (P3b) reach this RPC unnormalized when a client skips the MCP schema.
    return normalizePlanOwner(task.owner) === 'codex' || (risk !== '' && risk !== 'low')
        || complexity === 'high' || allowedFiles.length === 0 || allowedFiles.length > 10
        || ['architecture', 'migration', 'security', 'ambiguous', 'database', 'infra', 'review', 'design', 'auth'].includes(category)
        ? 'codex' : 'agy';
}

function verifyPlanArtifact(workspaceRoot, params, { fsImpl = fs, cryptoImpl = crypto } = {}) {
    let normalizedPath;
    try {
        normalizedPath = normalizeRepoPath(workspaceRoot, params.plan_path);
    } catch (cause) {
        throw new DualDaemonServerError('DUAL_PLAN_INVALID', 'plan_path must be a repository-relative path inside the workspace', { cause });
    }

    const absolutePath = path.join(workspaceRoot, ...normalizedPath.split('/'));
    let stat;
    let content;
    try {
        stat = fsImpl.statSync(absolutePath);
        if (!stat.isFile()) {
            throw new Error('not a regular file');
        }
        content = fsImpl.readFileSync(absolutePath);
    } catch (cause) {
        throw new DualDaemonServerError('DUAL_PLAN_INVALID', 'plan_path must reference a readable regular file', { cause });
    }

    const actualSha256 = cryptoImpl.createHash('sha256').update(content).digest('hex');
    if (actualSha256 !== params.plan_sha256) {
        throw new DualDaemonServerError(
            'DUAL_PLAN_HASH_MISMATCH',
            'plan_sha256 does not match the current plan artifact',
            { plan_path: normalizedPath, actual_sha256: actualSha256 }
        );
    }
    let manifest;
    try { manifest = JSON.parse(content.toString('utf8')); } catch { /* Legacy prose plans remain supported. */ }
    if (manifest && manifest.schema_version !== undefined && manifest.schema_version !== 1) {
        const parsed = require('./contracts').DualPlanManifestSchema.safeParse(manifest);
        if (!parsed.success) throw new DualDaemonServerError('DUAL_PLAN_INVALID', 'Invalid v2 plan manifest');
        manifest = parsed.data;
    }
    return { plan_path: normalizedPath, plan_sha256: actualSha256, manifest };
}

function unlinkOwnDiscovery(discoveryPath, fsImpl, expectedOwnership) {
    if (!fsImpl.existsSync(discoveryPath)) {
        return;
    }
    let rawContent;
    try {
        rawContent = fsImpl.readFileSync(discoveryPath, 'utf8');
    } catch {
        return;
    }
    let onDisk;
    try {
        onDisk = JSON.parse(rawContent);
    } catch {
        return;
    }
    if (
        onDisk &&
        typeof onDisk === 'object' &&
        onDisk.pid === expectedOwnership.pid &&
        onDisk.started_at === expectedOwnership.startedAt &&
        onDisk.workspace_id === expectedOwnership.workspaceId
    ) {
        try {
            fsImpl.unlinkSync(discoveryPath);
        } catch {
            // ignore unlink errors
        }
    }
}

const MAX_PAYLOAD_BYTES = 64 * 1024; // 64 KiB

function safeTokenCompare(expectedToken, candidateToken) {
    if (typeof expectedToken !== 'string' || typeof candidateToken !== 'string') {
        return false;
    }
    const expectedBuf = Buffer.from(expectedToken, 'utf8');
    const candidateBuf = Buffer.from(candidateToken, 'utf8');
    if (expectedBuf.length !== candidateBuf.length) {
        return false;
    }
    return crypto.timingSafeEqual(expectedBuf, candidateBuf);
}

function extractToken(req, body) {
    const authHeader = req.headers['authorization'];
    if (authHeader && typeof authHeader === 'string') {
        const parts = authHeader.trim().split(/\s+/);
        if (parts.length === 2 && parts[0].toLowerCase() === 'bearer') {
            return parts[1];
        }
    }
    if (body && typeof body === 'object' && typeof body.token === 'string') {
        return body.token;
    }
    return null;
}

function sendJsonResponse(res, statusCode, payload) {
    if (res.writableEnded) return;
    const bodyStr = JSON.stringify(payload);
    res.writeHead(statusCode, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': Buffer.byteLength(bodyStr),
    });
    res.end(bodyStr);
}

function sendError(res, statusCode, code, message, details = {}) {
    sendJsonResponse(res, statusCode, {
        error: {
            code,
            message,
            ...(Object.keys(details).length > 0 ? { details } : {}),
        },
    });
}

function discussionEnabledFromEnv(env) {
    // Host default-on (factory and executable); library sessions still require enabled === true.
    const flag = parseDiscussionEnv(env.OMNI_DUAL_DISCUSSION_ENABLED);
    // Off/invalid disables discussion: Phase 3 scout/review fail closed, with no cold fallback.
    return flag === 'on' || flag === 'unset';
}

// Shared (non-isolated) discussion turns run in the workspace root. Codex fell back
// to the process cwd, but the claude adapter requires an explicit cwd (P7f dual-8:
// SQUAD_RUNTIME_BAD_TURN on every coverage reconnaissance scout with a claude worker).
// P8 LANDING-4 (2026-11-21): the worker's CLI was resolved once when the daemon
// started, while its model was read per run. After the user switched worker-1 from
// claude to agy, the next run started the claude CLI with gemini-3.8-flash-high.
// Without an explicit runtime, the worker slot follows the binding on every use.
function sharedDiscussionAdapters({ workspaceRoot, workerRuntime, orchestratorRuntime,
    workerSlot = workerSlotAdapter, orchestratorSlot = orchestratorSlotAdapter }) {
    const codex = orchestratorSlot(orchestratorRuntime, { cwd: workspaceRoot });
    if (workerRuntime) return { codex, agy: workerSlot(workerRuntime, { cwd: workspaceRoot }) };
    const byRuntime = new Map();
    return {
        codex,
        get agy() {
            const runtime = resolveConfiguredWorkerRuntime(workspaceRoot);
            if (!byRuntime.has(runtime)) byRuntime.set(runtime, workerSlot(runtime, { cwd: workspaceRoot }));
            return byRuntime.get(runtime);
        },
    };
}

function createDaemonDiscussionHost({
    authorityStore, workspaceRoot,
    workerRuntime,
    // The astra slot follows the orchestrator runtime: codex, or claude (SPEC-SQUAD-P4 §5).
    orchestrator = resolveConfiguredOrchestrator(workspaceRoot),
    adapters = sharedDiscussionAdapters({ workspaceRoot, workerRuntime, orchestratorRuntime: orchestrator.runtime }),
    stateDir = path.join(workspaceRoot, '.omni', 'runs', 'dual-discussion'),
    seeds, preflight, recoveryProbes, createIsolatedAdapters,
}) {
    const astraModel = orchestrator.model ? { codex: orchestrator.model } : {};
    const astraSeed = (options) => orchestratorSlotSeed(orchestrator.runtime)({ ...options, ...(orchestrator.model ? { model: orchestrator.model } : {}) });
    return createDiscussionHost({
        enabled: true,
        adapters,
        stateDir,
        seeds: orchestrator.runtime === 'codex' ? seeds : { codex: astraSeed, ...seeds },
        models: astraModel,
        preflight, recoveryProbes,
        reclaimStaleOwner: process.env.OMNI_DUAL_DISCUSSION_RECLAIM_STALE_OWNER === '1',
        async createExecutionOptions(context) {
            const invalid = (message) => {
                const error = new Error(message);
                error.code = 'DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID';
                error.category = 'TERMINAL';
                throw error;
            };
            const current = authorityStore.derive();
            const task = current.tasks?.[context.taskId];
            const liveReference = task?.isolatedWorkspace?.reference;
            const matchesReference = (candidate) => candidate && ['bindingPath', 'bindingSha256',
                'workerBaselineSha256', 'workerContractSha256'].every((key) => candidate[key] === context.reference?.[key]);
            const prepared = authorityStore.readEvents().findLast((event) => event.type === 'task.workspace.prepared'
                && event.task_id === context.taskId && event.attempt === context.attempt
                && matchesReference(event.reference));
            let effectiveReference = liveReference;
            let revisionId;
            try {
                const { binding } = readTaskBinding(workspaceRoot, context.reference);
                revisionId = binding.revisionId;
                if (revisionId && task?.active_revision?.revision_id === revisionId
                    && task.active_revision.state === 'EXECUTING') effectiveReference = context.reference;
            } catch {
                // Keep the live authority path when candidate evidence cannot be read.
            }
            const failedConditions = [];
            if (current.sessionId !== context.sessionId) failedConditions.push('session');
            if (current.planRevision !== context.planRevision) failedConditions.push('plan_revision');
            if (task?.execution_mode !== 'isolated') failedConditions.push('execution_mode');
            if (task?.isolatedWorkspace?.attempt !== context.attempt) failedConditions.push('attempt');
            if (!prepared) failedConditions.push('prepared_missing');
            if (!matchesReference(effectiveReference)) failedConditions.push('reference_mismatch');
            // Preserve the existing short circuit: only authorize after identity matches.
            if (typeof context.authorize !== 'function'
                || (failedConditions.length === 0 && context.authorize() !== true)) failedConditions.push('authorize');
            if (failedConditions.length > 0) {
                logDaemonDiagnostic('isolated.discussion.identity.invalid', { task_id: context.taskId,
                    revision_id: revisionId, code: 'DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID',
                    message: `failed_conditions ${failedConditions.join(', ')}` });
                invalid('Execution does not match the prepared daemon authority');
            }
            assertOperationAuthorized({ authorityStore, taskId: context.taskId,
                leaseId: context.leaseId, operationId: context.operationId });
            let workerRoot;
            try {
                const verified = readTaskBinding(workspaceRoot, effectiveReference);
                workerRoot = fs.realpathSync.native(verified.workerRoot);
                const daemonRoot = fs.realpathSync.native(workspaceRoot);
                if (workerRoot !== fs.realpathSync.native(context.workerRoot)
                    || workerRoot === daemonRoot || !workerRoot.startsWith(daemonRoot + path.sep)
                    || verified.binding.sessionId !== context.sessionId || verified.binding.taskId !== context.taskId
                    || verified.binding.attempt !== context.attempt || verified.binding.planRevision !== context.planRevision) {
                    invalid('Private root does not match its authority binding');
                }
                const attemptDir = path.dirname(path.join(daemonRoot, effectiveReference.bindingPath));
                for (const [file, expected] of [['worker-baseline.json', effectiveReference.workerBaselineSha256],
                    ['worker-contract.json', effectiveReference.workerContractSha256]]) {
                    validateTaskPath(daemonRoot, path.relative(daemonRoot, path.join(attemptDir, file)).replace(/\\/g, '/'));
                    const bytes = fs.readFileSync(path.join(attemptDir, file));
                    if (crypto.createHash('sha256').update(bytes).digest('hex') !== expected) invalid('Worker evidence hash changed');
                    const value = JSON.parse(bytes.toString('utf8'));
                    if (file === 'worker-baseline.json' && value.identity?.id !== context.workerBaselineId) invalid('Worker baseline identity changed');
                }
                if (context.workerContractSha256 !== effectiveReference.workerContractSha256) invalid('Worker contract identity changed');
            } catch (error) {
                if (error.code === 'DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID') throw error;
                invalid('Private workspace evidence cannot be verified');
            }
            if (typeof context.spawnImpl !== 'function' || !context.signal || !context.env
                || context.env.GIT_CEILING_DIRECTORIES !== path.dirname(workerRoot).replace(/\\/g, '/')
                || Object.keys(context.env).some((key) => ['GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR'].includes(key.toUpperCase()))
                || typeof context.prespawnGuard !== 'function') invalid('Private execution hooks are incomplete');
            const hooks = { cwd: workerRoot, spawnImpl: context.spawnImpl, env: context.env,
                signal: context.signal, prespawnGuard: context.prespawnGuard };
            const model = context.workerModel;
            const effort = context.workerEffort;
            // A named worker brings its own runtime (SPEC-SQUAD-P5 §3); unnamed tasks use worker-1.
            const taskRuntime = task?.worker ? resolveConfiguredWorkerRuntime(workspaceRoot, { worker: task.worker })
                : (workerRuntime ?? resolveConfiguredWorkerRuntime(workspaceRoot));
            const configError = workerConfigurationError(model, effort, taskRuntime);
            if (configError) throw new DualDaemonServerError('DUAL_WORKER_CONFIG_MISSING', configError);
            const execution = createIsolatedAdapters ? await createIsolatedAdapters({ ...context, ...hooks }) : {
                adapters: { codex: orchestratorSlotAdapter(orchestrator.runtime, hooks),
                    agy: workerSlotAdapter(taskRuntime, { ...hooks, model, effort, isolatedRoot: true }) },
                seeds: { codex: (options) => (seeds?.codex ?? astraSeed)({ ...options, ...hooks }),
                    agy: (options) => (seeds?.agy ?? workerSlotSeed(taskRuntime))({ ...options, ...hooks, model, effort, isolatedRoot: true }) },
            };
            return { ...execution, models: { ...astraModel, ...execution.models, agy: model },
                efforts: { ...execution.efforts, agy: effort },
                preflight: execution.preflight ?? preflight, recoveryProbes: execution.recoveryProbes ?? recoveryProbes,
                assertQuiescent() {
                    const processes = authorityStore.derive().tasks?.[context.taskId]?.executions?.[context.leaseId]?.processes;
                    if (Object.values(processes ?? {}).some((child) => child.state !== 'exited')) {
                        const error = new Error('Isolated discussion still has tracked children');
                        error.code = 'DUAL_OPERATION_CHILDREN_ACTIVE';
                        error.discussionQuiescent = false;
                        throw error;
                    }
                },
                trustedExecutionContext: { workerRoot, spawnImpl: context.spawnImpl, env: context.env },
                signal: context.signal, prespawnGuard: context.prespawnGuard,
                authorize: context.authorize, leaseId: context.leaseId };
        },
        daemon: {
            replayAuthority: (records, time) => authorityStore.replayDiscussionAuthority(records, time),
            get sessionId() { return authorityStore.derive().sessionId; },
            getPlanRevision: () => authorityStore.derive().planRevision,
            readOperationLedger: () => {
                const records = authorityStore.readOperationRecords();
                let previousHash = '0'.repeat(64);
                const recordHashes = [];
                const content = records.map((record) => {
                    const envelope = { previous_hash: previousHash,
                        record_hash: computeEventHash(previousHash, record), record };
                    previousHash = envelope.record_hash;
                    recordHashes.push(previousHash);
                    return JSON.stringify(envelope) + '\n';
                }).join('');
                return { records, record_hashes: recordHashes,
                    content_sha256: content ? crypto.createHash('sha256').update(content).digest('hex') : null };
            },
            readLeaseEvents: () => {
                // readEvents validates the real ledger, then returns bare events.
                // Restore the envelopes required by discussion's authority replay.
                let previousHash = '0'.repeat(64);
                return authorityStore.readEvents().map((event) => {
                    const envelope = { previous_hash: previousHash,
                        event_hash: computeEventHash(previousHash, event), event };
                    previousHash = envelope.event_hash;
                    return envelope;
                });
            },
            workspaceRoot,
        },
    });
}

function daemonDiscussionOptions(host) {
    return { enabled: true, sessionResolver: host.sessionResolver,
        createIsolatedDiscussion: host.createIsolatedDiscussion };
}

function samePreflightAuthorityVersion(before, after) {
    return Boolean(before && after
        && before.sessionId === after.sessionId
        && before.workspaceId === after.workspaceId
        && before.workspaceRoot === after.workspaceRoot
        && before.sessionState === after.sessionState
        && before.planRevision === after.planRevision
        && before.lastSequence === after.lastSequence
        && before.lastHash === after.lastHash
        && before.lastEventId === after.lastEventId
        && JSON.stringify(before.currentBaseline) === JSON.stringify(after.currentBaseline));
}

function inspectFreshDiscoveredPreflight(derived, authorityStore) {
    if (!derived || derived.sessionState !== 'DISCOVERED' || derived.plan) return { fresh: false, integrityError: false };
    if (Object.keys(derived.tasks || {}).length !== 0
        || Object.keys(derived.leases || {}).length !== 0
        || Object.keys(derived.gates || {}).length !== 0) {
        return { fresh: false, integrityError: false };
    }
    if (typeof authorityStore.readEvents !== 'function' || typeof authorityStore.readOperationRecords !== 'function') {
        return { fresh: false, integrityError: true };
    }

    try {
        const events = authorityStore.readEvents();
        const operations = authorityStore.readOperationRecords();
        return {
            fresh: Array.isArray(events)
                && !events.some((event) => event.type === 'capability.result' && event.status === 'PASSED')
                && Array.isArray(operations)
                && operations.length === 0,
            integrityError: false,
        };
    } catch {
        return { fresh: false, integrityError: true };
    }
}

function sendResult(res, statusCode, result) {
    sendJsonResponse(res, statusCode, {
        result,
    });
}

async function startDaemonServer(options = {}) {
    // Fixed at start: the code this process actually runs, whatever changes on disk later.
    const buildId = options.buildId || currentBuildId();
    const {
        workspaceRoot = process.cwd(),
        authorityStore,
        clock = (() => new Date()),
        idleTimeoutMs = 0,
        port = 0,
        host = '127.0.0.1',
        fsImpl = fs,
        cryptoImpl = crypto,
        healthProbe,
        isProcessAlive,
        processIdentityMatches,
        capabilityPreflight,
        preflightRunner,
        orchestrator,
        agyCommand = 'agy',
        agyPrefixArgs = [],
        processRunner,
        gitRunner,
        planArtifactVerifier = verifyPlanArtifact,
        trustedQualityRunner = null,
        trustedUiAdapter = null,
    } = options;

    const effectivePreflight = capabilityPreflight || preflightRunner;

    if (host !== '127.0.0.1') {
        throw new DualDaemonServerError(
            'DUAL_SERVER_HOST_INVALID',
            `Daemon server can only bind to loopback address 127.0.0.1, got: ${host}`
        );
    }

    if (!authorityStore || typeof authorityStore.derive !== 'function') {
        throw new DualDaemonServerError(
            'DUAL_SERVER_INVALID_CONFIG',
            'authorityStore is required and must implement derive() and verifyIntegrity()'
        );
    }
    if (trustedQualityRunner !== null && typeof trustedQualityRunner !== 'function') {
        throw new DualDaemonServerError('DUAL_SERVER_INVALID_CONFIG', 'trustedQualityRunner must be a function or null');
    }
    if (trustedUiAdapter !== null && typeof trustedUiAdapter !== 'function') {
        throw new DualDaemonServerError('DUAL_SERVER_INVALID_CONFIG', 'trustedUiAdapter must be a function or null');
    }

    let canonicalWorkspaceRoot;
    try {
        canonicalWorkspaceRoot = fsImpl.realpathSync?.native
            ? fsImpl.realpathSync.native(workspaceRoot)
            : (fsImpl.realpathSync ? fsImpl.realpathSync(workspaceRoot) : path.resolve(workspaceRoot));
    } catch {
        canonicalWorkspaceRoot = path.resolve(workspaceRoot);
    }

    const configuredSnapshotBaseline = () => createConfiguredSnapshotBaseline({
        root: canonicalWorkspaceRoot,
        fsImpl,
        cryptoImpl,
    });

    const discussionHost = orchestrator === undefined && discussionEnabledFromEnv(process.env)
        ? createDaemonDiscussionHost({ authorityStore, workspaceRoot: canonicalWorkspaceRoot }) : null;

    // SPEC-UI-MODELS §4 (M3): model/effort changes requested in omni ui, applied at each role's safe point.
    const bindingChanges = options.bindingChanges !== undefined ? options.bindingChanges
        : require('./binding-change-apply').createBindingChangeApplier({ workspaceRoot: canonicalWorkspaceRoot });

    const effectiveOrchestrator = orchestrator !== undefined ? orchestrator : createOrchestratorAdapter({
        workspaceRoot: canonicalWorkspaceRoot,
        authorityStore,
        bindingChanges,
        clock,
        agyCommand,
        agyPrefixArgs,
        workerModel: options.workerModel,
        workerEffort: options.workerEffort,
        processRunner,
        gitRunner,
        ...(discussionHost ? { discussion: daemonDiscussionOptions(discussionHost) } : {}),
    });

    const bindingCoordinator = options.bindingCoordinator || createBindingCoordinator({
        authority: authorityStore,
        activityBarrier: options.activityBarrier || null,
        readConfig: options.readConfig || (async () => ({ revision: 'initial', raw: null })),
        // No writer wired in: refuse instead of reporting a binding as applied when nothing was written.
        applyConfig: options.applyConfig || (async () => {
            throw Object.assign(new Error('binding.apply has no config writer in this daemon'), { code: 'BINDING_APPLY_UNCONFIGURED', status: 501 });
        }),
        readDraft: options.readDraft || (async (id) => null),
        verifyPreflight: options.verifyPreflight || null,
        journalDir: path.join(canonicalWorkspaceRoot, '.omni', 'journals'),
        fsImpl,
    });

    const workspaceId = computeWorkspaceId(canonicalWorkspaceRoot, cryptoImpl);
    const runtimeDir = getRuntimeDir(canonicalWorkspaceRoot);
    const startedAt = new Date(clock()).toISOString();
    const pid = process.pid;

    // Acquire exclusive single-instance daemon lock
    let lockHandle;
    try {
        lockHandle = await acquireDaemonLock({
            runtimeDir,
            workspaceId,
            pid,
            startedAt,
            healthProbe,
            isProcessAlive,
            processIdentityMatches,
            fsImpl,
            clock,
        });
    } catch (err) {
        if (err instanceof DualDaemonLockError) {
            throw err;
        }
        throw new DualDaemonServerError(
            'DUAL_LOCK_ERROR',
            `Failed to acquire lock: ${err.message}`,
            { cause: err }
        );
    }

    // P8 orphaned daemon: once the lock on disk no longer names this daemon (removed,
    // or taken by another daemon), this process must not write the ledger and must
    // stop. The guard refuses every append; the watchdog starts the shutdown.
    const lockLost = () => typeof lockHandle.isHeld === 'function' && !lockHandle.isHeld();
    if (typeof authorityStore.setWriteGuard === 'function') {
        authorityStore.setWriteGuard(() => {
            if (lockLost()) {
                throw Object.assign(new Error('This daemon no longer holds its workspace lock; the ledger is closed to it'),
                    { code: 'DUAL_DAEMON_LOCK_LOST' });
            }
        });
    }
    const lockCheckMs = Number.isFinite(options.lockCheckMs) && options.lockCheckMs > 0 ? options.lockCheckMs : 5_000;
    let lockWatchdog = null;
    let lockWasLost = false;
    // P8 LANDING-4: the daemon's libuv threadpool wedged. Every fs/dns request stayed
    // queued while the event loop and lease renewals ran on, so a review hung silently
    // with its lease alive. A daemon whose own fs probe never answers stops, so its
    // lease lapses into a classified harness failure instead of a hang.
    const ioCheckMs = Number.isFinite(options.ioCheckMs) && options.ioCheckMs > 0 ? options.ioCheckMs : 30_000;
    const ioTimeoutMs = Number.isFinite(options.ioTimeoutMs) && options.ioTimeoutMs > 0 ? options.ioTimeoutMs : 20_000;
    let ioWatchdog = null;
    let ioWedged = false;

    const token = cryptoImpl.randomBytes(32).toString('hex');
    const qualityExecutionInFlight = new Map();
    const trustedUiExecutions = new Map();
    let isStopped = false;
    const shutdownController = new AbortController();
    let idleTimer = null;
    let lastActivityTime = Date.now();
    let activeSessionValidator = null;

    function getActiveSessionValidator() {
        if (activeSessionValidator) return activeSessionValidator;
        try {
            const records = authorityStore.readValidatorRecords();
            const states = new Map();
            for (const r of records) {
                if (r.type === 'started') {
                    states.set(r.run_id, { runId: r.run_id, purpose: r.purpose, active: true, settled: false });
                } else if (r.type === 'settled') {
                    const st = states.get(r.run_id);
                    if (st) { st.active = false; st.settled = true; }
                }
            }
            for (const st of states.values()) {
                if (st.active && !st.settled) {
                    return { runId: st.runId, purpose: st.purpose, persisted: true };
                }
            }
        } catch {
            // ignore
        }
        return null;
    }

    const server = http.createServer((req, res) => {
        lastActivityTime = Date.now();

        // 1. Method check: POST only
        if (req.method !== 'POST') {
            return sendError(res, 405, 'DUAL_METHOD_NOT_ALLOWED', 'Only POST method is allowed');
        }

        // 2. Content-Type check: application/json
        const contentType = req.headers['content-type'] || '';
        if (!contentType.toLowerCase().startsWith('application/json')) {
            return sendError(
                res,
                415,
                'DUAL_CONTENT_TYPE_INVALID',
                'Content-Type must be application/json'
            );
        }

        // 3. Collect body with 64 KiB size limit
        const chunks = [];
        let bytesReceived = 0;
        let tooLarge = false;

        req.on('data', (chunk) => {
            if (tooLarge) return;
            bytesReceived += chunk.length;
            if (bytesReceived > MAX_PAYLOAD_BYTES) {
                tooLarge = true;
                req.pause();
                sendError(
                    res,
                    413,
                    'DUAL_REQUEST_TOO_LARGE',
                    `Request exceeds maximum size limit of ${MAX_PAYLOAD_BYTES} bytes`
                );
                return;
            }
            chunks.push(chunk);
        });

        req.on('end', () => {
            if (tooLarge) return;

            const bodyStr = Buffer.concat(chunks).toString('utf8');
            let body;
            try {
                body = JSON.parse(bodyStr);
            } catch (err) {
                return sendError(
                    res,
                    400,
                    'DUAL_MALFORMED_JSON',
                    `Malformed JSON body: ${err.message}`
                );
            }

            if (!body || typeof body !== 'object' || Array.isArray(body)) {
                return sendError(
                    res,
                    400,
                    'DUAL_MALFORMED_JSON',
                    'Request body must be a JSON object'
                );
            }

            // 4. Protocol version check: 1
            if (body.protocol_version !== 1) {
                return sendError(
                    res,
                    400,
                    'DUAL_PROTOCOL_VERSION_INVALID',
                    `Unsupported protocol_version: ${body.protocol_version}`
                );
            }

            // 5. Authentication check: bearer token
            const candidateToken = extractToken(req, body);
            if (!candidateToken || !safeTokenCompare(token, candidateToken)) {
                return sendError(
                    res,
                    401,
                    'DUAL_UNAUTHORIZED',
                    'Missing or invalid bearer authorization token'
                );
            }

            // 6. Workspace ID check
            if (!body.workspace_id || body.workspace_id !== workspaceId) {
                return sendError(
                    res,
                    403,
                    'DUAL_WORKSPACE_MISMATCH',
                    `Workspace mismatch: request targeted ${body.workspace_id || 'unspecified'}`
                );
            }

            const method = body.method;
            const params = body.params || body;

            // Session ID correlation check if session is initialized
            let derivedState;
            try {
                derivedState = authorityStore.derive();
            } catch {
                derivedState = null;
            }

            if (derivedState && derivedState.sessionId) {
                const methodsRequiringSessionId = [
                    'session.status',
                    'coverage.inspect',
                    'coverage.approve',
                    'hook.evaluate',
                    'quality.execute',
                    'completion.evaluate',
                    'plan.register',
                    'session.resume',
                    'task.qc',
                    'acceptance.review.prepare',
                    'acceptance.review.submit',
                    'task.reply',
                    'task.correct',
                    'task.recovery.configure',
                    'task.failure.classify',
                    'task.recovery.grant',
                    'task.recovery.reopen',
                    'task.reject_handoff',
                    'task.recover',
                    'task.revision.request', 'task.revision.start', 'task.revision.status', 'task.revision.cancel', 'task.revision.promote',
                    'dual.task.revision.request', 'dual.task.revision.start', 'dual.task.revision.status', 'dual.task.revision.cancel', 'dual.task.revision.promote',
                    'acceptance.correction.start',
                    'acceptance.correction.complete',
                    'session.block',
                    'session.unblock',
                    'gate.decide',
                    'inbox.post', 'inbox.read', 'inbox.ack',
                ];
                if (methodsRequiringSessionId.includes(method)) {
                    const requestedSessionId = (params && params.session_id !== undefined) ? params.session_id : body.session_id;
                    if (!requestedSessionId || typeof requestedSessionId !== 'string' || requestedSessionId.trim().length === 0) {
                        return sendError(
                            res,
                            400,
                            'DUAL_SESSION_REQUIRED',
                            `session_id is required for ${method} when an active session exists`
                        );
                    }
                    if (requestedSessionId !== derivedState.sessionId) {
                        return sendError(
                            res,
                            403,
                            'DUAL_SESSION_MISMATCH',
                            `Session ID mismatch: active session is ${derivedState.sessionId}, request specified ${requestedSessionId}`
                        );
                    }
                } else if (method !== 'session.begin' && params.session_id && params.session_id !== derivedState.sessionId) {
                    return sendError(
                        res,
                        403,
                        'DUAL_SESSION_MISMATCH',
                        `Session ID mismatch: active session is ${derivedState.sessionId}, request specified ${params.session_id}`
                    );
                }
            }

            // 7. Dispatch RPC method
            handleRpcMethod(method, params, res);
        });
    });

    function handleRpcMethod(method, params, res) {
        const activeValidator = getActiveSessionValidator();
        if (activeValidator) {
            if (method === 'health') {
                return handleHealth(res);
            }
            if (method === 'session.status') {
                return handleSessionStatus(params, res);
            }
            if (method === 'completion.evaluate') {
                return handleCompletionEvaluate(params, res);
            }
            if (method === 'quality.execute' && !activeValidator.persisted) {
                if (Number.isSafeInteger(params?.cycle_index) && activeValidator.cycleIndex === params.cycle_index) {
                    return handleQualityExecute(params, res);
                }
            }
            if (method === 'hook.evaluate') {
                const hookEvent = params?.hook_event_name || params?.event_name || params?.hookEventName;
                const isNonMutatingEvent = ['SessionStart', 'UserPromptSubmit', 'PostToolUse'].includes(hookEvent);
                const isReadOperation = params?.operation === 'read';
                if ((isReadOperation || isNonMutatingEvent) && params?.operation !== 'external') {
                    return handleHookEvaluate(params, res);
                }
            }
            if (method === 'daemon.stop') {
                return sendError(res, 409, 'DUAL_VALIDATOR_ACTIVE', 'Cannot stop daemon while a validator run is active', {
                    activeRun: { runId: activeValidator.runId, purpose: activeValidator.purpose },
                });
            }
            return sendError(res, 409, 'DUAL_VALIDATOR_ACTIVE', 'A validator run is currently active in this session', {
                activeRun: { runId: activeValidator.runId, purpose: activeValidator.purpose },
            });
        }

        switch (method) {
            case 'dual.task.revision.request': case 'task.revision.request':
            case 'dual.task.revision.start': case 'task.revision.start':
            case 'dual.task.revision.status': case 'task.revision.status':
            case 'dual.task.revision.cancel': case 'task.revision.cancel':
            case 'dual.task.revision.promote': case 'task.revision.promote':
                return handleTaskRevision(method, params, res);
            case 'health':
                return handleHealth(res);
            case 'session.begin':
                return handleSessionBegin(params, res);
            case 'session.status':
                return handleSessionStatus(params, res);
            case 'coverage.inspect':
                return handleCoverageInspect(params, res);
            case 'coverage.approve':
                return handleCoverageApprove(params, res);
            case 'plan.register':
                return handlePlanRegister(params, res);
            case 'session.resume':
                return handleSessionResume(params, res);
            case 'hook.evaluate':
                // Product authority is an additional gate; the existing security
                // and scope guard still evaluates every permitted operation.
                if (params.hook_event_name === 'PreToolUse' && ['write', 'execute'].includes(params.operation)) {
                    const current = authorityStore.derive();
                    if (current.plan) {
                        const coverage = inspectRuntimeCoverage(canonicalWorkspaceRoot, { derived: current });
                        if (!['PASSED', 'LEGACY_UNCHECKED'].includes(coverage.state)) return sendResult(res, 200, {
                            decision: 'deny', permissionDecision: 'deny', code: 'SPEC_COVERAGE_REQUIRED', coverage,
                            reason: 'SPEC_COVERAGE_REQUIRED', permissionDecisionReason: 'SPEC_COVERAGE_REQUIRED' });
                    }
                }
                return handleHookEvaluate(params, res);
            case 'quality.execute':
                return handleQualityExecute(params, res);
            case 'completion.evaluate':
                return handleCompletionEvaluate(params, res);
            case 'task.qc':
                return handleIsolatedQc(params, res);
            case 'acceptance.review.prepare':
                return handleAcceptanceReviewPrepare(params, res);
            case 'acceptance.review.submit':
                return handleAcceptanceReviewSubmit(params, res);
            case 'task.reply':
                return handleTaskReply(params, res);
            case 'task.correct':
                return handleTaskCorrection(params, res);
            case 'task.recovery.configure':
            case 'task.failure.classify':
            case 'task.recovery.grant':
            case 'task.recovery.reopen':
                return handleTaskRecoveryPolicy(method, params, res);
            case 'task.reject_handoff':
                return handleTaskHandoffRejection(params, res);
            case 'task.recover':
                return handleTaskRecovery(params, res);
            case 'acceptance.correction.start':
                return handleAcceptanceCorrectionStart(params, res);
            case 'acceptance.correction.complete':
                return handleAcceptanceCorrectionComplete(params, res);
            case 'session.block':
                return handleSessionBlock(params, res);
            // Human only: `omni dual session unblock` on a TTY with the session id typed
            // back; no MCP tool maps to this method.
            case 'session.unblock':
                return handleSessionUnblock(params, res);
            // Human approval (SPEC-SQUAD-P3 §5.3): called by `omni squad approve` on a
            // TTY with the code it printed; no MCP tool maps to this method.
            case 'gate.decide':
                return handleGateDecide(params, res);
            // User inbox (SPEC-SQUAD-P6 §4): `omni ui` posts; the orchestrator reads and
            // acks through omni_dual_inbox or the prompt hook.
            case 'inbox.post':
            case 'inbox.read':
            case 'inbox.ack':
                return handleInbox(method, params, res);
            case 'binding.apply':
                return handleBindingApply(params, res);
            case 'daemon.stop':
                return handleDaemonStop(res);
            default:
                return sendError(
                    res,
                    404,
                    'DUAL_METHOD_NOT_FOUND',
                    `Method not found: ${method}`
                );
        }
    }

    async function handleBindingApply(params, res) {
        try {
            const result = await bindingCoordinator.apply(params || {});
            return sendResult(res, 200, result);
        } catch (err) {
            return sendError(
                res,
                err.status || 409,
                err.code || 'BINDING_APPLY_FAILED',
                err.message
            );
        }
    }

    function handleHealth(res) {
        let integrity;
        let derived;
        try {
            integrity = authorityStore.verifyIntegrity();
            derived = authorityStore.derive();
        } catch (err) {
            return sendError(
                res,
                500,
                'DUAL_INTEGRITY_CORRUPT',
                `Authority store integrity check failed: ${err.message}`
            );
        }

        if (!integrity || !integrity.valid) {
            return sendError(
                res,
                500,
                'DUAL_INTEGRITY_CORRUPT',
                'Authority store integrity invalid'
            );
        }

        const address = server.address();
        sendResult(res, 200, {
            status: 'healthy',
            protocol_version: 1,
            // Callers restart a daemon running older code once it is idle (daemon-freshness.js).
            build_id: buildId,
            active_leases: Object.values((derived && derived.leases) || {}).filter((lease) => lease.status === 'active').length,
            validator_active: Boolean(getActiveSessionValidator()),
            workspace_id: workspaceId,
            workspace_root: canonicalWorkspaceRoot,
            pid,
            started_at: startedAt,
            session_id: (derived && derived.sessionId) ? derived.sessionId : null,
            session_state: (derived && derived.sessionState) ? derived.sessionState : null,
            current_baseline: (derived && derived.currentBaseline) ? derived.currentBaseline : null,
            endpoint: {
                host: '127.0.0.1',
                port: address ? address.port : 0,
            },
            authority: {
                valid: true,
                event_count: integrity.eventCount,
                last_sequence: integrity.lastSequence,
                last_hash: integrity.lastHash,
            },
        });
    }

    async function handleQualityExecute(params, res) {
        try {
            if (!params || !Number.isSafeInteger(params.cycle_index)
                || ![1, 2, 3].includes(params.cycle_index)
                || Object.keys(params).some((key) => !['session_id', 'cycle_index'].includes(key))) {
                return sendError(res, 400, 'DUAL_QUALITY_EXECUTION_INVALID', 'Quality execution requires only session_id and cycle_index 1..3');
            }
            if (!trustedQualityRunner) {
                return sendError(res, 400, 'DUAL_QUALITY_ATTESTATION_REQUIRED', 'Fresh quality evidence requires a daemon-owned runner in the current daemon process');
            }
            const derived = authorityStore.derive();
            const policy = derived.plan?.acceptance_policy || derived.plan?.acceptancePolicy;
            if (!policy) {
                return sendError(res, 400, 'DUAL_QUALITY_ARTIFACT_BINDING', 'Legacy session has no persisted acceptance policy; create a new run before executing fresh quality evidence');
            }
            const taskIds = Object.keys(derived.tasks || {});
            const completedTaskIdsNow = taskIds.filter((taskId) => derived.tasks[taskId]?.state === 'TASK_VERIFIED');
            const allTasksVerified = taskIds.length > 0 && completedTaskIdsNow.length === taskIds.length;
            const expectedSessionState = allTasksVerified ? 'ACCEPTANCE' : 'EXECUTING';
            const finalizedReplayState = allTasksVerified && derived.sessionState === 'VERIFIED';
            if (taskIds.length === 0 || (derived.sessionState !== expectedSessionState && !finalizedReplayState)) {
                return sendError(res, 400, 'DUAL_QC_UNVERIFIED_TASK',
                    `Quality checkpoint requires session state ${expectedSessionState}; verified ${completedTaskIdsNow.length}/${taskIds.length} in ${derived.sessionState}`);
            }
            const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
            let diffFingerprint;
            if (derived.currentBaseline?.kind === 'snapshot') {
                const initialSnapshot = readInitialSnapshot({
                    authorityDir,
                    sessionId: derived.sessionId,
                    workspaceId: derived.workspaceId,
                    workspaceRoot: canonicalWorkspaceRoot,
                    fsImpl,
                    cryptoImpl,
                });
                const { baseline: snapBaseline, excludedPaths } = configuredSnapshotBaseline();
                diffFingerprint = snapBaseline.fingerprint(initialSnapshot.identity, initialSnapshot.manifest, { excludedPaths }).patchSha256;
            } else {
                diffFingerprint = captureDiffFingerprint({
                    repoRoot: canonicalWorkspaceRoot,
                    baseCommit: derived.currentBaseline?.id,
                    excludedPaths: ['.omni'],
                }).patchSha256;
            }
            const registeredCommands = qualityValidationCommands(derived);
            const qualityPlan = buildQualityPlan(canonicalWorkspaceRoot, fsImpl, { validationCommands: registeredCommands });
            const qualityLedger = createQualityLedger({
                authorityStore,
                readDiffFingerprint: () => diffFingerprint,
            });
            let cycleHistory;
            try {
                cycleHistory = qualityLedger.inspectCycle(params.cycle_index);
            } catch (error) {
                if (['DUAL_QUALITY_PRIOR_CYCLE_NOT_PASSED', 'DUAL_QUALITY_LATER_CYCLE_EXISTS'].includes(error.code)) {
                    return sendError(res, 409, 'DUAL_QUALITY_CYCLE_ORDER',
                        `Quality cycle ${params.cycle_index} requires earlier PASSED cycles in the current source generation`);
                }
                return sendError(res, 400, error.code || 'DUAL_QUALITY_EXECUTION_FAILED', error.message || 'Quality cycle history is invalid');
            }
            if (finalizedReplayState && !cycleHistory.successfulEvent) {
                return sendError(res, 409, 'DUAL_SESSION_VERIFIED',
                    'A verified session can replay only a previously successful quality checkpoint from the current generation');
            }
            if (cycleHistory.successfulEvent && cycleHistory.unresolvedExecutions.length > 0) {
                return sendError(res, 409, 'DUAL_QUALITY_EXECUTION_CONFLICT',
                    `Quality cycle ${params.cycle_index} has both a successful gate and an unresolved attested attempt`);
            }
            const priorExecution = cycleHistory.successfulExecution || cycleHistory.unresolvedExecutions[0] || null;
            const attempt = priorExecution ? priorExecution.attempt : cycleHistory.attempts + 1;
            if (attempt > 3) {
                return sendError(res, 409, 'DUAL_QC_ATTEMPT_EXHAUSTED', `Quality cycle ${params.cycle_index} has exhausted its three attempts in this source generation`);
            }
            const completedTaskIds = priorExecution
                ? [...priorExecution.completed_task_ids]
                : completedTaskIdsNow;
            const cycleThreshold = Math.ceil(taskIds.length * params.cycle_index / 3);
            if (completedTaskIds.length < cycleThreshold
                || completedTaskIds.some((taskId) => derived.tasks[taskId]?.state !== 'TASK_VERIFIED')) {
                return sendError(res, 400, 'DUAL_QC_UNVERIFIED_TASK',
                    `Quality cycle ${params.cycle_index} requires at least ${cycleThreshold} currently verified tasks in its bound checkpoint`);
            }
            const expected = {
                sessionId: derived.sessionId,
                workspaceId: derived.workspaceId,
                baseline: derived.currentBaseline,
                planRevision: derived.planRevision,
                policySha256: hashAcceptancePolicy(policy),
                diffFingerprint,
                cycleIndex: params.cycle_index,
                attempt,
                totalTasks: taskIds.length,
                completedTaskIds,
                workspaceRoot: canonicalWorkspaceRoot,
                commandPlan: qualityPlan.commands,
            };
            const executionId = deriveQualityExecutionId({
                workspaceRoot: canonicalWorkspaceRoot,
                sessionId: derived.sessionId,
                workspaceId: derived.workspaceId,
                baseline: derived.currentBaseline,
                planRevision: derived.planRevision,
                policySha256: hashAcceptancePolicy(policy),
                diffFingerprint,
                cycleIndex: params.cycle_index,
                attempt,
                totalTasks: taskIds.length,
                completedTaskIds,
                commandPlan: qualityPlan.commands,
            }, { fsImpl });
            const existingAnchor = priorExecution || derived.qualityExecutions?.[executionId] || null;
            if (existingAnchor && existingAnchor.execution_id !== executionId) {
                return sendError(res, 409, 'DUAL_QUALITY_EXECUTION_CONFLICT',
                    `Quality cycle ${params.cycle_index} attempt ${attempt} is durably anchored under a different runtime or execution identity; no validators were run and no authority or artifact state was changed. Preserve this session and start a new session if the runtime change is intentional.`);
            }
            const attemptIdentity = qualityExecutionBinding(expected, executionId, null);
            const conflictingAttempt = existingAnchor ? null : Object.values(derived.qualityExecutions || {}).find((anchor) =>
                sameQualityExecutionAttemptIdentity(anchor, attemptIdentity));
            if (conflictingAttempt) {
                return sendError(res, 409, 'DUAL_QUALITY_EXECUTION_CONFLICT',
                    `Quality cycle ${params.cycle_index} attempt ${attempt} already has a durable execution under a different execution ID; no validators were run. Do not increment the attempt automatically.`);
            }

            const runQualityExecution = async () => {
                const executed = await trustedQualityRunner({
                    mode: 'execute',
                    authorityDir,
                    authorityStore,
                    workspaceRoot: canonicalWorkspaceRoot,
                    expected,
                    ...(existingAnchor ? { executionAttestation: existingAnchor } : {}),
                });
                const qualityEvidence = parseContract(QualityEvidenceSchema, executed?.quality_evidence, 'quality_evidence');
                if (executed?.execution_id !== qualityEvidence.provenance.execution_id
                    || executed.execution_id !== executionId
                    || !digestEqual(executed?.artifact_sha256, qualityEvidence.evidence_sha256)) {
                    throw new DualDaemonServerError('DUAL_QUALITY_ATTESTATION_INVALID',
                        'Daemon-owned runner returned inconsistent execution evidence');
                }

                let current;
                try {
                    current = authorityStore.derive();
                } catch (error) {
                    throw new DualDaemonServerError('DUAL_QUALITY_ATTESTATION_INVALID',
                        `Authority changed or became unreadable during quality execution: ${error.message}`);
                }
                const currentPolicy = current.plan?.acceptance_policy || current.plan?.acceptancePolicy;
                const currentTaskIds = Object.keys(current.tasks || {});
                const currentCompletedIds = currentTaskIds.filter((taskId) => current.tasks[taskId]?.state === 'TASK_VERIFIED');
                const currentAllTasksVerified = currentTaskIds.length > 0 && currentCompletedIds.length === currentTaskIds.length;
                const currentExpectedSessionState = currentAllTasksVerified ? 'ACCEPTANCE' : 'EXECUTING';
                const currentCommands = qualityValidationCommands(current);
                const currentPlan = buildQualityPlan(canonicalWorkspaceRoot, fsImpl, { validationCommands: currentCommands });
                const currentIsSuccessfulFinalizedReplay = Boolean(existingAnchor && cycleHistory.successfulEvent
                    && current.sessionState === 'VERIFIED');
                if (current.sessionId !== derived.sessionId || current.workspaceId !== derived.workspaceId
                    || current.planRevision !== derived.planRevision
                    || !sameJsonValue(current.currentBaseline, derived.currentBaseline)
                    || !currentPolicy || !digestEqual(hashAcceptancePolicy(currentPolicy), hashAcceptancePolicy(policy))
                    || !sameOrderedValues(currentTaskIds, taskIds)
                    || (current.sessionState !== currentExpectedSessionState && !currentIsSuccessfulFinalizedReplay)
                    || (existingAnchor
                        ? completedTaskIds.some((taskId) => current.tasks[taskId]?.state !== 'TASK_VERIFIED')
                        : !sameOrderedValues(currentCompletedIds, completedTaskIds))
                    || !sameJsonValue(currentPlan.commands, qualityPlan.commands)) {
                    throw new DualDaemonServerError('DUAL_QUALITY_ATTESTATION_INVALID',
                        'Session, plan, policy, task, or command identity changed during daemon-owned quality execution');
                }
                let postExecutionFingerprint;
                if (current.currentBaseline?.kind === 'snapshot') {
                    const initialSnapshot = readInitialSnapshot({
                        authorityDir,
                        sessionId: current.sessionId,
                        workspaceId: current.workspaceId,
                        workspaceRoot: canonicalWorkspaceRoot,
                        fsImpl,
                        cryptoImpl,
                    });
                    const { baseline: snapBaseline, excludedPaths } = configuredSnapshotBaseline();
                    postExecutionFingerprint = snapBaseline.fingerprint(
                        initialSnapshot.identity,
                        initialSnapshot.manifest,
                        { excludedPaths },
                    ).patchSha256;
                } else {
                    postExecutionFingerprint = captureDiffFingerprint({
                        repoRoot: canonicalWorkspaceRoot,
                        baseCommit: current.currentBaseline?.id,
                        excludedPaths: ['.omni'],
                    }).patchSha256;
                }
                if (!digestEqual(postExecutionFingerprint, diffFingerprint)) {
                    throw new DualDaemonServerError('DUAL_QUALITY_SOURCE_DRIFT',
                        'Source diff fingerprint changed during daemon-owned quality execution');
                }
                const verified = verifyQualityExecutionArtifact({
                    authorityDir,
                    qualityEvidence,
                    fsImpl,
                    expected,
                });
                if (!digestEqual(verified.sha256, executed.artifact_sha256)) {
                    throw new DualDaemonServerError('DUAL_QUALITY_ATTESTATION_INVALID',
                        'Daemon-owned quality artifact changed before execution completed');
                }

                const eventBinding = qualityExecutionBinding(expected, executionId, executed.artifact_sha256);
                const currentAnchor = authorityStore.derive().qualityExecutions?.[executionId];
                if (existingAnchor || currentAnchor) {
                    const anchor = currentAnchor || existingAnchor;
                    if (!sameQualityExecutionBinding(anchor, eventBinding)) {
                        throw new DualDaemonServerError('DUAL_QUALITY_ATTESTATION_INVALID',
                            'Durable quality execution attestation conflicts with the current execution identity');
                    }
                } else {
                    appendQualityExecutionAttestation(authorityStore, eventBinding);
                }
                return Object.freeze({ quality_evidence: qualityEvidence });
            };

            let pending = qualityExecutionInFlight.get(executionId);
            if (!pending) {
                activeSessionValidator = {
                    runId: executionId,
                    purpose: 'quality',
                    cycleIndex: params.cycle_index,
                    sessionId: derived.sessionId,
                };
                pending = (async () => {
                    try {
                        return await runQualityExecution();
                    } finally {
                        if (activeSessionValidator?.runId === executionId) {
                            activeSessionValidator = null;
                        }
                    }
                })();
                qualityExecutionInFlight.set(executionId, pending);
            }
            try {
                return sendResult(res, 200, await pending);
            } finally {
                if (qualityExecutionInFlight.get(executionId) === pending) {
                    qualityExecutionInFlight.delete(executionId);
                }
            }
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_QUALITY_EXECUTION_FAILED', error.message || 'Daemon-owned quality execution failed');
        }
    }

    async function handleIsolatedQc(params, res) {
        try {
            if (!params || typeof params.task_id !== 'string' || !Number.isSafeInteger(params.plan_revision)
                || Object.keys(params).some((key) => !['session_id', 'task_id', 'plan_revision', 'revision_id'].includes(key))) {
                const code = params?.review_evidence || params?.reviewEvidence
                    ? 'DUAL_REVIEW_ATTESTATION_REQUIRED' : 'DUAL_QC_INVALID_SCHEMA';
                return sendError(res, 400, code, 'Isolated QC requires task ID, plan revision, and prior daemon-owned review attestation');
            }
            if (params.revision_id) {
                const candidate = authorityStore.derive().tasks[params.task_id]?.active_revision;
                if (candidate?.revision_id !== params.revision_id) throw new Error('Candidate changed');
                if (candidate.state === 'EXECUTING') authorityStore.recordRevisionPhase({ taskId: params.task_id,
                    revisionId: params.revision_id, from: 'EXECUTING', to: 'QC',
                    candidateSha256: candidate.isolatedHandoff?.result_sha256 });
            }
            const qcStore = params.revision_id ? authorityStore.forRevision(params.task_id, params.revision_id) : authorityStore;
            // SPEC-SQUAD-P5 §2.4: the reviewer's APPROVE comes before any command QC.
            const reviewedTask = qcStore.derive().tasks[params.task_id];
            const reviewer = !params.revision_id && reviewedTask?.state !== 'TASK_VERIFIED' ? boundReviewer() : null;
            if (reviewer && !reviewApproved(reviewedTask)) {
                const exhausted = reviewBudgetExhausted(reviewedTask, reviewer);
                if (needsReview(reviewedTask) && !exhausted) runPendingReviews().catch(() => {});
                return sendResult(res, 200, { status: reviewedTask?.handoffRejection ? 'REVIEW_REJECTED'
                    : exhausted ? 'REVIEW_BUDGET_EXHAUSTED' : 'AWAITING_REVIEW',
                    task_id: params.task_id, qc_review: reviewedTask?.qcReview || null, session_id: params.session_id,
                    verified: false, session_state: authorityStore.derive().sessionState });
            }
            const result = await completeIsolatedTask({ workspaceRoot: canonicalWorkspaceRoot, authorityStore: qcStore,
                sessionId: params.session_id, taskId: params.task_id, planRevision: params.plan_revision,
                ...(params.revision_id ? { revisionChecks: () => require('./task-revision').runRevisionChecks({
                    workspaceRoot: canonicalWorkspaceRoot, authorityStore, taskId: params.task_id,
                    revisionId: params.revision_id, phase: 'pre_integration' }) } : {}) });
            if (params.revision_id && result.status === 'QC_VALIDATED') {
                const checked = result.checked;
                authorityStore.recordRevisionPhase({ taskId: params.task_id, revisionId: params.revision_id,
                    from: 'QC', to: 'READY', candidateSha256: checked.candidateDigest });
                result.status = 'READY';
            }
            return sendResult(res, 200, { ...result, session_id: params.session_id,
                verified: false, session_state: authorityStore.derive().sessionState });
        } catch (error) {
            // The cause, when it names no path, saves a hunt through private artifacts.
            const cause = typeof error.message === 'string' && !/[/\\]/.test(error.message) ? `: ${error.message.slice(0, 300)}` : '';
            return sendError(res, 400, error.code || 'DUAL_ISOLATED_QC_FAILED', `Isolated QC failed${cause}; inspect authority state and preserved private artifacts`);
        }
    }

    function resolveReviewExecutionBinding(derived, taskId, planRevision, reviewPhase) {
        if (derived.planRevision !== planRevision) {
            const error = new Error('Review plan revision does not match the registered plan');
            error.code = 'DUAL_ACCEPTANCE_REVIEW_STALE';
            throw error;
        }
        const task = derived.tasks?.[taskId];
        if (!task) {
            const error = new Error('Review task is not registered');
            error.code = 'DUAL_REVIEW_EXECUTION_MISMATCH';
            throw error;
        }
        const policy = derived.plan?.acceptance_policy || derived.plan?.acceptancePolicy;
        if (!policy) {
            const error = new Error('Acceptance review requires a registered policy');
            error.code = 'DUAL_ACCEPTANCE_CORRECTION_POLICY_REQUIRED';
            throw error;
        }
        const policySha256 = hashAcceptancePolicy(policy);

        if (derived.revisionContext && task.isolatedHandoff?.result_sha256) {
            return { task, policy, policySha256, resultSha256: task.isolatedHandoff.result_sha256,
                diffFingerprint: task.isolatedHandoff.result_sha256,
                reviewPhase: reviewPhase === 'post_integration' ? 'post_integration' : 'pre_integration' };
        }

        if (derived.sessionState === 'EXECUTING' && task.execution_mode === 'isolated'
            && task.state !== 'TASK_VERIFIED' && task.isolatedHandoff?.result_sha256) {
            return {
                task,
                policy,
                policySha256,
                resultSha256: task.isolatedHandoff.result_sha256,
                diffFingerprint: task.isolatedHandoff.result_sha256,
                reviewPhase: 'pre_integration',
            };
        }

        if (derived.sessionState === 'ACCEPTANCE' && task.state === 'TASK_VERIFIED') {
            if (derived.currentBaseline?.kind !== 'git') {
                const error = new Error('Post-integration review currently requires a Git baseline');
                error.code = 'DUAL_ACCEPTANCE_REVIEW_INVALID';
                throw error;
            }
            const current = captureCorrectionState(canonicalWorkspaceRoot, derived.currentBaseline.id);
            return {
                task,
                policy,
                policySha256,
                resultSha256: current.diff_fingerprint,
                diffFingerprint: current.diff_fingerprint,
                reviewPhase: 'post_integration',
            };
        }

        const error = new Error('Task is not ready for a daemon-owned acceptance review');
        error.code = 'DUAL_ACCEPTANCE_REVIEW_INVALID';
        throw error;
    }

    function handleAcceptanceReviewPrepare(params, res) {
        try {
            const allowedKeys = new Set(['session_id', 'task_id', 'plan_revision', 'revision_id', 'review_phase']);
            if (!params || Object.keys(params).some((key) => !allowedKeys.has(key))
                || typeof params.task_id !== 'string' || !Number.isSafeInteger(params.plan_revision)) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_REVIEW_INVALID', 'Review prepare requires task and plan revision');
            }
            const reviewStore = params.revision_id ? authorityStore.forRevision(params.task_id, params.revision_id) : authorityStore;
            const derived = reviewStore.derive();
            const binding = resolveReviewExecutionBinding(derived, params.task_id, params.plan_revision, params.review_phase);
            // A verdict on a binding stays immutable, except a review that could not
            // judge: one that reported BLOCKED/UNAVAILABLE and nothing FAILED may be
            // repeated with a fresh execution once the missing evidence exists, and its
            // attestation supersedes the earlier gate (omni-p8-test LANDING-4: the
            // Lighthouse measurement arrived after the production review was BLOCKED).
            const undecided = (execution) => {
                const results = derived.reviewAttestations?.[execution.review_execution_id]?.check_results;
                return Array.isArray(results) && results.some((item) => ['BLOCKED', 'UNAVAILABLE'].includes(item.status))
                    && !results.some((item) => item.status === 'FAIL');
            };
            const matching = Object.values(derived.reviewExecutions || {}).find((execution) =>
                !undecided(execution)
                && execution.task_id === params.task_id
                && execution.plan_revision === params.plan_revision
                && execution.policy_sha256 === binding.policySha256
                && execution.result_sha256 === binding.resultSha256
                && execution.diff_fingerprint === binding.diffFingerprint
                && execution.review_phase === binding.reviewPhase);
            if (matching) return sendResult(res, 200, matching);

            const execution = {
                schema_version: 1,
                review_execution_id: crypto.randomUUID(),
                session_id: derived.sessionId,
                task_id: params.task_id,
                plan_revision: params.plan_revision,
                policy_sha256: binding.policySha256,
                result_sha256: binding.resultSha256,
                diff_fingerprint: binding.diffFingerprint,
                review_phase: binding.reviewPhase,
                reviewer_role: 'codex',
                provenance_mode: 'fresh',
            };
            reviewStore.append({ schema_version: 2, type: 'review.execution.prepared', execution });
            return sendResult(res, 200, execution);
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_ACCEPTANCE_REVIEW_INVALID', 'Acceptance review preparation was rejected');
        }
    }

    function handleAcceptanceReviewSubmit(params, res) {
        try {
            if (params?.review_evidence || params?.reviewEvidence) {
                return sendError(res, 400, 'DUAL_REVIEW_ATTESTATION_REQUIRED', 'Caller-computable review evidence is not trusted');
            }
            if (params?.review_submission && typeof params.review_submission === 'object'
                && ['policy_sha256', 'result_sha256', 'evidence_sha256', 'reviewer_role', 'provenance_mode']
                    .some((key) => Object.prototype.hasOwnProperty.call(params.review_submission, key))) {
                return sendError(res, 400, 'DUAL_REVIEW_ATTESTATION_REQUIRED', 'Caller-computable review bindings are not trusted');
            }
            const allowedKeys = new Set(['session_id', 'task_id', 'plan_revision', 'review_submission', 'revision_id', 'review_phase']);
            if (!params || Object.keys(params).some((key) => !allowedKeys.has(key))
                || typeof params.task_id !== 'string' || !Number.isSafeInteger(params.plan_revision)) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_REVIEW_INVALID', 'Review submit requires task, plan revision, and untrusted findings');
            }
            const parsedSubmission = ReviewSubmissionSchema.safeParse(params.review_submission);
            if (!parsedSubmission.success) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_REVIEW_INVALID', 'Review findings schema is invalid');
            }
            const reviewStore = params.revision_id ? authorityStore.forRevision(params.task_id, params.revision_id) : authorityStore;
            const derived = reviewStore.derive();
            const execution = derived.reviewExecutions?.[parsedSubmission.data.review_execution_id];
            if (!execution || execution.session_id !== derived.sessionId
                || execution.task_id !== params.task_id || execution.plan_revision !== params.plan_revision) {
                return sendError(res, 409, 'DUAL_REVIEW_EXECUTION_MISMATCH', 'Review execution does not match this session, task, or revision');
            }
            const binding = resolveReviewExecutionBinding(derived, params.task_id, params.plan_revision, params.review_phase);
            if (execution.policy_sha256 !== binding.policySha256
                || execution.result_sha256 !== binding.resultSha256
                || execution.diff_fingerprint !== binding.diffFingerprint
                || execution.review_phase !== binding.reviewPhase) {
                return sendError(res, 409, 'DUAL_REVIEW_EXECUTION_MISMATCH', 'Review execution bindings are stale or mismatched');
            }

            const attestation = createReviewAttestation(execution, parsedSubmission.data);
            const existingAttestation = derived.reviewAttestations?.[execution.review_execution_id];
            if (existingAttestation && existingAttestation.attestation_sha256 !== attestation.attestation_sha256) {
                return sendError(res, 409, 'DUAL_ACCEPTANCE_EVIDENCE_CONFLICT', 'Review execution was already consumed by different findings');
            }
            const evidence = reviewAttestationEvidence(existingAttestation || attestation);
            const result = evaluateAttestedReview(binding.policy, evidence, {
                reviewPhase: execution.review_phase,
                taskId: params.task_id,
                resultSha256: binding.resultSha256,
            });
            if (!existingAttestation && result.status !== 'NEEDS_REVIEW') {
                reviewStore.append({ schema_version: 2, type: 'review.attested', attestation });
            }

            return sendResult(res, 200, {
                status: result.status,
                task_id: params.task_id,
                result_sha256: binding.resultSha256,
                review_execution_id: execution.review_execution_id,
                attestation_sha256: (existingAttestation || attestation).attestation_sha256,
                ...(result.status === 'NEEDS_REVIEW' ? { missing: result.missing } : {}),
                ...(result.status === 'NEEDS_FIX' ? { failed: result.failed, correction_grant: result.correction_grant || null } : {}),
            });
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_ACCEPTANCE_REVIEW_INVALID', 'Acceptance review findings were rejected');
        }
    }

    async function handleTaskRevision(method, params, res) {
        try {
            const result = await require('./task-revision').revisionRpc({
                method, params, authorityStore, workspaceRoot: canonicalWorkspaceRoot,
                dispatch: (derived, target) => dispatchWorker(derived, target),
            });
            if (method.endsWith('.start') && result.acknowledged) {
                logDaemonDiagnostic('revision.start.acknowledged', { task_id: params.task_id, revision_id: result.revision_id });
            }
            if (method.endsWith('.request') && effectiveOrchestrator?.prepareCoverage) {
                const current = authorityStore.derive();
                const candidate = current.tasks[params.task_id]?.active_revision;
                if (candidate?.contract.candidate_plan && candidate.state === 'REQUESTED') {
                    await effectiveOrchestrator.prepareCoverage({ ...current,
                        revisionContext: { revision_id: candidate.revision_id, attempt: candidate.attempt,
                            task_id: params.task_id, contract_digest: candidate.contract_sha256,
                            plan: candidate.contract.candidate_plan } });
                }
            }
            return sendResult(res, 200, result);
        } catch (error) {
            return sendError(res, 409, error.code || 'DUAL_REVISION_INVALID', error.message);
        }
    }

    function handleTaskReply(params, res) {
        try {
            if (!params || Object.keys(params).some((key) => !['session_id', 'task_id', 'plan_revision', 'message_id', 'reply_to', 'body', 'revision_id', 'attempt', 'context_scope'].includes(key))
                || typeof params.reply_to !== 'string' || typeof params.body !== 'string') {
                return sendError(res, 400, 'DUAL_MESSAGE_INVALID', 'Controller reply requires bounded task/message identifiers and content');
            }
            const messageStore = params.revision_id ? authorityStore.forRevision(params.task_id, params.revision_id) : authorityStore;
            const result = postTaskMessage({ authorityStore: messageStore, sessionId: params.session_id, planRevision: params.plan_revision,
                taskId: params.task_id, messageId: params.message_id, kind: 'reply', body: params.body, replyTo: params.reply_to, contextScope: params.context_scope });
            scheduleContextReconciliation();
            return sendResult(res, 200, result);
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_MESSAGE_INVALID', 'Reply could not be correlated to a waiting task');
        }
    }

    function handleTaskHandoffRejection(params, res) {
        try {
            // Parse the original untrusted object before adding daemon-owned dependencies.
            const { revision_id: revisionId, ...rejectionInput } = params || {};
            const parsed = TaskHandoffRejectionInputSchema.safeParse(rejectionInput);
            if (!parsed.success) return sendError(res, 400, 'DUAL_HANDOFF_REJECTION_INVALID', 'Invalid bounded handoff rejection submission');
            return sendResult(res, 200, rejectTaskHandoff({ ...parsed.data,
                workspaceRoot: canonicalWorkspaceRoot, authorityStore: revisionId ? authorityStore.forRevision(params.task_id, revisionId) : authorityStore }));
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_HANDOFF_REJECTION_INVALID', 'Handoff rejection could not be bound to the current released attempt');
        }
    }

    function handleTaskRecoveryPolicy(method, params, res) {
        const extra = method === 'task.recovery.configure' ? ['harness_limit', 'total_limit']
            : method === 'task.recovery.grant' ? ['grant_id', 'expected_attempt']
                : method === 'task.recovery.reopen' ? ['base_attempt', 'reason'] : [];
        try {
            if (!params || Object.keys(params).some((key) => !['session_id', 'task_id', 'plan_revision', 'revision_id', ...extra].includes(key))) {
                return sendError(res, 400, 'DUAL_CORRECTION_INVALID', 'Recovery accepts lineage and finite policy/grant fields only; classification comes from daemon evidence');
            }
            const recoveryStore = params.revision_id ? authorityStore.forRevision(params.task_id, params.revision_id) : authorityStore;
            assertRuntimeCoverage(canonicalWorkspaceRoot, { derived: recoveryStore.derive() });
            const args = { workspaceRoot: canonicalWorkspaceRoot, authorityStore: recoveryStore, sessionId: params.session_id,
                planRevision: params.plan_revision, taskId: params.task_id };
            const result = method === 'task.recovery.configure'
                ? configureTaskRecovery({ ...args, harnessLimit: params.harness_limit, totalLimit: params.total_limit })
                : method === 'task.failure.classify' ? classifyTaskFailure(args)
                    : method === 'task.recovery.reopen' ? reopenTaskRecovery({ ...args, baseAttempt: params.base_attempt, reason: params.reason })
                        : grantTaskRecovery({ ...args, grantId: params.grant_id, expectedAttempt: params.expected_attempt });
            return sendResult(res, 200, result);
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_CORRECTION_INVALID',
                'Recovery stopped: inspect current failure evidence, configure finite limits, classify, then request a matching unused grant');
        }
    }

    // F20: a correction request carries its own bounded recovery authority, as
    // Orca retries a technical failure itself under its breaker. The daemon
    // derives everything from its own evidence: it records the classification;
    // for a harness failure with no policy yet it applies a default policy
    // (worker 2, harness 2, total 4) and issues one single-use grant bound to this
    // failure. The tools never exposed these steps, so a harness correction was
    // refused with DUAL_CORRECTION_POLICY_REQUIRED (omni-p8-test 9daa0c14).
    // O7: like Orca's breaker, which counts only failed starts, harness faults get
    // their own two recoveries on top of the two worker corrections, so a host
    // fault never spends the quality loop (9daa0c14 lost its last recovery that way).
    function prepareRecoveryAuthority(recoveryStore, params) {
        const task = recoveryStore.derive().tasks?.[params.task_id];
        // A repeated request replays with the grant its first call bound.
        const replayed = [task?.correction, ...(task?.previousAttempts || []).map((attempt) => attempt.correction)]
            .find((correction) => correction?.request_id === params.request_id);
        if (replayed) return replayed.grant_id;
        if (!task?.lastOutcome) return undefined;
        const { classifyFailure, failureEvidence } = require('./correction-policy');
        const category = classifyFailure(task).category;
        if (category === 'unknown' || (category === 'worker' && !task.recoveryPolicy)) return undefined;
        const args = { workspaceRoot: canonicalWorkspaceRoot, authorityStore: recoveryStore, sessionId: params.session_id,
            planRevision: params.plan_revision, taskId: params.task_id };
        if (!task.recoveryPolicy) configureTaskRecovery({ ...args, harnessLimit: 2, totalLimit: 4 });
        classifyTaskFailure(args);
        if (category !== 'harness') return undefined;
        const current = recoveryStore.derive();
        const digest = failureEvidence(current.tasks[params.task_id], current);
        const existing = (current.tasks[params.task_id].recoveryGrants || []).find((grant) => grant.failure_sha256 === digest && !grant.consumed);
        if (existing) return existing.grant_id;
        const grantId = `hg-${crypto.createHash('sha256').update(String(params.request_id)).digest('hex').slice(0, 40)}`;
        grantTaskRecovery({ ...args, grantId, expectedAttempt: params.expected_attempt });
        return grantId;
    }

    function handleTaskCorrection(params, res) {
        try {
            if (!params || Object.keys(params).some((key) => !['session_id', 'task_id', 'plan_revision', 'request_id', 'expected_attempt', 'reason', 'grant_id', 'revision_id'].includes(key))) {
                return sendError(res, 400, 'DUAL_CORRECTION_INVALID', 'Correction cannot modify registered scope or task fields');
            }
            const recoveryStore = params.revision_id ? authorityStore.forRevision(params.task_id, params.revision_id) : authorityStore;
            assertRuntimeCoverage(canonicalWorkspaceRoot, { derived: recoveryStore.derive() });
            const grantId = params.grant_id || prepareRecoveryAuthority(recoveryStore, params);
            const result = requestTaskCorrection({ workspaceRoot: canonicalWorkspaceRoot, authorityStore: recoveryStore,
                sessionId: params.session_id, planRevision: params.plan_revision, taskId: params.task_id,
                requestId: params.request_id, expectedAttempt: params.expected_attempt, reason: params.reason, grantId });
            return sendResult(res, 200, result);
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_CORRECTION_INVALID', 'Correction requires a failed released attempt within the retry budget');
        }
    }

    function handleTaskRecovery(params, res) {
        try {
            if (!params || Object.keys(params).some((key) => !['session_id', 'task_id', 'plan_revision', 'revision_id'].includes(key))) {
                return sendError(res, 400, 'DUAL_RECOVERY_UNSAFE', 'Recovery accepts task lineage only, never caller-supplied PIDs');
            }
            const recoveryStore = params.revision_id ? authorityStore.forRevision(params.task_id, params.revision_id) : authorityStore;
            return sendResult(res, 200, recoverTaskLease({ workspaceRoot: canonicalWorkspaceRoot, authorityStore: recoveryStore,
                sessionId: params.session_id, taskId: params.task_id, planRevision: params.plan_revision }));
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_RECOVERY_UNSAFE', 'Task process recovery could not be proven safe');
        }
    }

    function handleAcceptanceCorrectionStart(params, res) {
        try {
            if (!params || typeof params !== 'object') {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', 'Request body must be an object');
            }
            const allowedKeys = new Set(['session_id', 'task_id', 'reason',
                'correction_id', 'expected_sequence', 'start_fingerprint', 'failure_check_id']);
            if (Object.keys(params).some((key) => !allowedKeys.has(key))) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', 'Correction request contains unsupported fields');
            }
            const taskId = params.task_id;
            if (!taskId || typeof taskId !== 'string') {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', 'task_id is required');
            }
            const reason = params.reason;
            if (!reason || typeof reason !== 'string' || reason.trim().length === 0 || reason.length > 2048) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', 'reason must be a non-empty string up to 2048 chars');
            }
            if (!Number.isSafeInteger(params.expected_sequence) || params.expected_sequence < 0
                || !/^[0-9a-f]{64}$/.test(params.start_fingerprint || '')
                || typeof params.failure_check_id !== 'string' || !params.failure_check_id.trim()) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', 'expected_sequence, start_fingerprint, and failure_check_id are required');
            }
            const derived = authorityStore.derive();
            if (derived.sessionState !== 'ACCEPTANCE') {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_NOT_IN_ACCEPTANCE', `Acceptance correction only allowed from ACCEPTANCE state, currently ${derived.sessionState}`);
            }
            if (derived.legacyAcceptanceCorrection || derived.legacy_acceptance_correction) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_LEGACY', 'Historical correction records are read-only and cannot grant new authority');
            }
            if (derived.activeAcceptanceCorrection) {
                if (derived.activeAcceptanceCorrection.legacy === true) {
                    return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_LEGACY', 'Historical correction records are read-only and cannot grant new authority');
                }
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_ACTIVE', `Another acceptance correction is already in progress: ${derived.activeAcceptanceCorrection.correctionId}`);
            }
            const task = derived.tasks ? derived.tasks[taskId] : null;
            if (!task) {
                return sendError(res, 404, 'DUAL_TASK_NOT_FOUND', `Task ${taskId} not found`);
            }
            if (task.state !== 'TASK_VERIFIED') {
                return sendError(res, 400, 'DUAL_TASK_NOT_VERIFIED', `Task ${taskId} is in state ${task.state}, must be TASK_VERIFIED`);
            }

            const acceptancePolicy = derived.plan?.acceptance_policy || derived.plan?.acceptancePolicy;
            if (!acceptancePolicy || !Array.isArray(acceptancePolicy.checks)) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_POLICY_REQUIRED', 'Correction authority requires a registered acceptance policy');
            }
            const correctionGrant = (acceptancePolicy.correction_grants || []).find((grant) => grant.failure_check_id === params.failure_check_id
                && grant.task_id === taskId);
            if (!correctionGrant) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_FAILURE_INVALID', 'failure_check_id has no registered correction grant for this task');
            }
            const reviewEvents = authorityStore.readEvents();
            const derivedCorrections = derived.acceptanceCorrections || [];
            const failedEvent = reviewEvents.slice().reverse().find((event) => {
                const attestedFailure = event.type === 'review.attested'
                    && event.attestation?.review_phase === 'post_integration'
                    && event.attestation.task_id === taskId
                    && event.attestation.check_results.some((result) => result.check_id === params.failure_check_id
                        && result.status === 'FAIL');
                const legacyGateFailure = event.type === 'gate.result'
                    && (event.gate_id === params.failure_check_id || event.gate_id === `acceptance-${params.failure_check_id}`)
                    && event.status === 'FAILED'
                    && event.task_id === taskId
                    && event.details?.check_id === params.failure_check_id
                    && event.details?.review_phase === 'post_integration';
                return (attestedFailure || legacyGateFailure)
                    && !derivedCorrections.some((correction) => correction.failureSequence === event.sequence
                        && correction.failureCheckId === params.failure_check_id)
                    && !derivedCorrections.some((correction) => correction.status === 'PASSED'
                        && (correction.failureEvidenceSha256 === (event.attestation?.evidence_sha256 || event.evidence_sha256)
                            || correction.failureResultSha256 === (event.attestation?.result_sha256 || event.details?.result_sha256)));
            });
            if (!failedEvent) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_FAILURE_REQUIRED', 'A durable failed acceptance check is required before correction');
            }
            if (params.expected_sequence !== derived.lastSequence) {
                return sendError(res, 409, 'DUAL_ACCEPTANCE_CORRECTION_STALE', 'Correction expected_sequence does not match the current authority sequence');
            }
            let startState;
            try {
                if (derived.currentBaseline?.kind !== 'git') {
                    return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', 'Correction currently requires a Git baseline');
                }
                startState = captureCorrectionState(canonicalWorkspaceRoot, derived.currentBaseline.id);
            } catch (error) {
                return sendError(res, 400, error.code || 'DUAL_DIFF_FAILED', 'Unable to capture correction start state');
            }
            if (!digestEqual(params.start_fingerprint, startState.diff_fingerprint)) {
                return sendError(res, 409, 'DUAL_ACCEPTANCE_CORRECTION_STALE', 'Correction start_fingerprint does not match the current integrated workspace');
            }
            const failedResultSha256 = failedEvent.attestation?.result_sha256 || failedEvent.details?.result_sha256;
            const failedEvidenceSha256 = failedEvent.attestation?.evidence_sha256 || failedEvent.evidence_sha256;
            if (failedResultSha256 !== startState.diff_fingerprint) {
                return sendError(res, 409, 'DUAL_ACCEPTANCE_CORRECTION_STALE', 'Correction failure evidence does not match the current integrated workspace');
            }

            const taskAllowed = (task.allowed_files || task.allowedFiles || []).map((f) => f.replace(/\\/g, '/'));
            const normAllowed = [];
            for (const file of correctionGrant.allowed_files) {
                const norm = normalizeRepoPath(canonicalWorkspaceRoot, file);
                if (!taskAllowed.includes(norm)) {
                    return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_SCOPE_EXCEEDED', `File ${file} (${norm}) is not within task ${taskId} registered allowed_files`);
                }
                if (normAllowed.includes(norm)) {
                    return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', `Duplicate allowed file: ${norm}`);
                }
                normAllowed.push(norm);
            }

            const priorAttempts = (derived.acceptanceCorrections || []).filter((c) => c.taskId === taskId);
            const attempt = priorAttempts.length + 1;
            if (attempt > 3) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_LIMIT_EXCEEDED', `Maximum 3 acceptance corrections exceeded for task ${taskId}`);
            }

            const correctionId = params.correction_id || cryptoImpl.randomUUID();
            authorityStore.append({
                schema_version: 2,
                type: 'acceptance.correction.started',
                correction_id: correctionId,
                task_id: taskId,
                attempt,
                allowed_files: normAllowed,
                reason,
                validation_commands: correctionGrant.validation_commands,
                expected_sequence: params.expected_sequence,
                start_fingerprint: startState.diff_fingerprint,
                start_state_sha256: startState.state_sha256,
                start_files: startState.files,
                start_state_entries: startState.entries,
                failure_check_id: params.failure_check_id,
                failure_sequence: failedEvent.sequence,
                failure_evidence_sha256: failedEvidenceSha256,
                failure_result_sha256: failedResultSha256,
            });

            return sendResult(res, 200, {
                started: true,
                session_id: derived.sessionId,
                correction_id: correctionId,
                task_id: taskId,
                attempt,
                allowed_files: normAllowed,
                reason,
                expected_sequence: params.expected_sequence,
                start_fingerprint: startState.diff_fingerprint,
                failure_check_id: params.failure_check_id,
            });
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_ACCEPTANCE_CORRECTION_INVALID', error.message);
        }
    }

    async function handleAcceptanceCorrectionComplete(params, res) {
        try {
            if (!params || typeof params !== 'object') {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', 'Request body must be an object');
            }
            const completionKeys = new Set(['session_id', 'correction_id', 'summary']);
            if (Object.keys(params).some((key) => !completionKeys.has(key))) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', 'Correction completion does not accept caller-supplied status, validator, or commands');
            }
            const derived = authorityStore.derive();
            if (derived.sessionState !== 'ACCEPTANCE') {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_NOT_IN_ACCEPTANCE', `Acceptance correction only allowed from ACCEPTANCE state, currently ${derived.sessionState}`);
            }
            const active = derived.activeAcceptanceCorrection;
            if (!active) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_NOT_FOUND', 'No active acceptance correction in progress');
            }
            if (active.legacy === true) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_LEGACY', 'Historical correction records are read-only and cannot grant new authority');
            }
            if (params.correction_id && params.correction_id !== active.correctionId) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_MISMATCH', `Correction ID mismatch: active is ${active.correctionId}, request specified ${params.correction_id}`);
            }

            const commandsToRun = active.validationCommands || [];
            if (!Array.isArray(commandsToRun) || commandsToRun.length === 0) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_INVALID', 'Correction has no registered validator commands');
            }

            let status = 'PASSED';
            let failureSummary = null;

            const correctionRunId = crypto.randomUUID();
            activeSessionValidator = {
                runId: correctionRunId,
                purpose: 'acceptance-correction',
                sessionId: derived.sessionId,
                correctionId: active.correctionId,
            };

            let lifecycleWriter = null;
            let lifecycleHandle = null;
            try {
                lifecycleWriter = createValidatorLifecycleWriter(authorityStore);
                lifecycleHandle = lifecycleWriter.begin({
                    runId: correctionRunId,
                    sessionId: derived.sessionId,
                    workspaceId: derived.workspaceId,
                    planRevision: derived.planRevision,
                    baselineId: derived.expectedBaseline?.id || derived.currentBaseline?.id || '0'.repeat(64),
                    baselineKind: derived.expectedBaseline?.kind || derived.currentBaseline?.kind || 'snapshot',
                    sourceFingerprint: active.startFingerprint || derived.currentBaseline?.id || '0'.repeat(64),
                    purpose: 'acceptance-correction',
                    commandPolicyDigest: derived.plan?.acceptancePolicySha256 || '0'.repeat(64),
                    correctionId: active.correctionId,
                    attempt: active.attempt,
                });
            } catch (lifecycleErr) {
                if (lifecycleErr.code === 'DUAL_VALIDATOR_RUN_CONFLICT') {
                    activeSessionValidator = null;
                    return sendError(res, 409, 'DUAL_VALIDATOR_ACTIVE', lifecycleErr.message);
                }
            }

            const correctionStartedAt = Date.now();
            let totalStdoutBytes = 0;
            let totalStderrBytes = 0;
            const allStdoutText = [];
            const allStderrText = [];

            try {
                for (let i = 0; i < commandsToRun.length; i++) {
                    const cmd = commandsToRun[i];
                    const parsedCommand = ValidationCommandSchema.safeParse(cmd);
                    if (!parsedCommand.success) {
                        status = 'FAILED';
                        failureSummary = 'Registered correction validator has an invalid typed command';
                        break;
                    }
                    const { program, args } = parsedCommand.data;
                    const cwd = path.resolve(canonicalWorkspaceRoot, parsedCommand.data.cwd || '.');
                    const relativeCwd = path.relative(canonicalWorkspaceRoot, cwd);
                    if (relativeCwd.startsWith('..') || path.isAbsolute(relativeCwd) || !fs.existsSync(cwd)) {
                        status = 'FAILED';
                        failureSummary = 'Registered correction validator cwd escapes the workspace';
                        break;
                    }
                    const resCmd = await runBoundedCommandAsync({
                        program,
                        args,
                        cwd,
                    }, {
                        timeoutMs: 30000,
                        cwd,
                        workspaceRoot: canonicalWorkspaceRoot,
                        commandIndex: i,
                        runId: correctionRunId,
                        purpose: 'acceptance-correction',
                    });
                    if (resCmd.stdout) {
                        totalStdoutBytes += Buffer.byteLength(resCmd.stdout);
                        allStdoutText.push(resCmd.stdout);
                    }
                    if (resCmd.stderr) {
                        totalStderrBytes += Buffer.byteLength(resCmd.stderr);
                        allStderrText.push(resCmd.stderr);
                    }
                    if (!resCmd.ok) {
                        status = 'FAILED';
                        const cmdStr = `${program} ${redactArgv(args).join(' ')}`.trim();
                        const errText = resCmd.error || (resCmd.stderr ? resCmd.stderr.trim() : null) || resCmd.failure || `exit code ${resCmd.exit_code}`;
                        failureSummary = redactDiagnostic(
                            `Command failed: ${cmdStr}: ${errText}`,
                            { maxLength: 2048 }
                        );
                        break;
                    }
                }

                if (lifecycleWriter && lifecycleHandle) {
                    const allOk = status === 'PASSED';
                    const joinedStdout = allStdoutText.join('\n');
                    const joinedStderr = allStderrText.join('\n');
                    const joinedOutput = `${joinedStdout}${joinedStderr ? `\n${joinedStderr}` : ''}`;
                    const ownedResult = {
                        runId: correctionRunId,
                        purpose: 'acceptance-correction',
                        commandIndex: 0,
                        exitCode: allOk ? 0 : 1,
                        signal: null,
                        failure: allOk ? null : (failureSummary || 'command-failed'),
                        durationMs: Math.max(1, Date.now() - correctionStartedAt),
                        stdoutBytes: totalStdoutBytes,
                        stderrBytes: totalStderrBytes,
                        stdoutSha256: crypto.createHash('sha256').update(joinedStdout).digest('hex'),
                        stderrSha256: crypto.createHash('sha256').update(joinedStderr).digest('hex'),
                        outputSha256: crypto.createHash('sha256').update(joinedOutput).digest('hex'),
                        stdoutSummary: joinedStdout.slice(0, 4096),
                        stderrSummary: joinedStderr.slice(0, 4096),
                        stdoutSummaryTruncated: false,
                        stderrSummaryTruncated: false,
                        outputTruncated: false,
                        stdoutComplete: true,
                        stderrComplete: true,
                        outputComplete: true,
                        cancellationCode: null,
                        cleanupVerified: true,
                        activeOwnedProcesses: 0,
                        ownership: process.platform === 'win32' ? 'windows-job' : 'posix-process-group',
                    };
                    lifecycleWriter.settle({
                        capability: lifecycleHandle.capability,
                        ownedResult,
                        resultAnchor: { digest: '0'.repeat(64) },
                    });
                }
            } catch (err) {
                if (lifecycleWriter && lifecycleHandle) {
                    try {
                        lifecycleWriter.settle({
                            capability: lifecycleHandle.capability,
                            ownedResult: {
                                runId: correctionRunId,
                                purpose: 'acceptance-correction',
                                commandIndex: 0,
                                exitCode: 1,
                                signal: null,
                                failure: err.message || 'execution-error',
                                durationMs: 1,
                                stdoutBytes: 0,
                                stderrBytes: 0,
                                stdoutSha256: '0'.repeat(64),
                                stderrSha256: '0'.repeat(64),
                                outputSha256: '0'.repeat(64),
                                stdoutSummary: '',
                                stderrSummary: err.message || '',
                                stdoutSummaryTruncated: false,
                                stderrSummaryTruncated: false,
                                outputTruncated: false,
                                stdoutComplete: false,
                                stderrComplete: true,
                                outputComplete: false,
                                cancellationCode: null,
                                cleanupVerified: true,
                                activeOwnedProcesses: 0,
                                ownership: process.platform === 'win32' ? 'windows-job' : 'posix-process-group',
                            },
                            resultAnchor: { digest: '0'.repeat(64) },
                        });
                    } catch {}
                }
                throw err;
            } finally {
                if (activeSessionValidator?.runId === correctionRunId) {
                    activeSessionValidator = null;
                }
            }

            if (derived.currentBaseline?.kind === 'git' && active.startStateSha256) {
                let currentState;
                try {
                    currentState = captureCorrectionState(canonicalWorkspaceRoot, derived.currentBaseline.id);
                } catch (error) {
                    return sendError(res, 400, error.code || 'DUAL_DIFF_FAILED', 'Unable to capture correction completion state');
                }
                if (!digestEqual(active.startFingerprint, currentState.diff_fingerprint)
                    && active.startStateSha256 === currentState.state_sha256) {
                    // Fingerprint can change only when the state changed; this is
                    // defensive corruption detection, not a success shortcut.
                    return sendError(res, 409, 'DUAL_ACCEPTANCE_CORRECTION_STALE', 'Correction workspace state is inconsistent');
                }
                // A correction started under an older exclusion list may name runtime paths.
                const runtimePaths = ['.omni', ...DEFAULT_RUNTIME_PATHS].map((item) => String(item).replace(/\\/g, '/').replace(/\/+$/, ''));
                const startFiles = new Set((active.startFiles || []).filter((file) => !runtimePaths.some((prefix) => file === prefix || file.startsWith(`${prefix}/`))));
                const allChanged = new Set([...startFiles, ...currentState.files]);
                const changed = [];
                for (const file of allChanged) {
                    const before = active.startStateEntries?.[file];
                    const after = currentState.entries[file];
                    if (JSON.stringify(before ?? null) !== JSON.stringify(after ?? null)) changed.push(file);
                }
                const allowed = new Set(active.allowedFiles || []);
                const unauthorized = changed.filter((file) => !allowed.has(file));
                if (unauthorized.length) {
                    return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_SCOPE_EXCEEDED', `Correction changed unauthorized files: ${unauthorized.join(', ')}`);
                }
            }

            let diffInfo;
            if (derived.currentBaseline.kind === 'snapshot') {
                let initialSnapshot;
                try {
                    initialSnapshot = readInitialSnapshot({
                        authorityDir,
                        sessionId: derived.sessionId,
                        workspaceId: derived.workspaceId,
                        workspaceRoot: canonicalWorkspaceRoot,
                        fsImpl,
                        cryptoImpl,
                    });
                } catch (err) {
                    return sendError(res, 400, 'DUAL_SNAPSHOT_CORRUPT', `Failed to read initial snapshot: ${err.message}`);
                }
                const { baseline: snapBaseline, excludedPaths } = configuredSnapshotBaseline();
                const captured = snapBaseline.capture();
                diffInfo = computeSnapshotManifestFingerprint(
                    initialSnapshot.identity,
                    initialSnapshot.manifest,
                    captured.identity,
                    captured.manifest,
                    { cryptoImpl, excludedPaths }
                );
            } else if (derived.currentBaseline.kind === 'git') {
                try {
                    diffInfo = captureDiffFingerprint({
                        repoRoot: canonicalWorkspaceRoot,
                        baseCommit: derived.currentBaseline.id,
                        excludedPaths: ['.omni'],
                    });
                } catch (err) {
                    return sendError(res, 400, 'DUAL_DIFF_FAILED', `Failed to measure workspace diff: ${err.message}`);
                }
            } else {
                return sendError(res, 400, 'DUAL_BASELINE_INVALID', `Unsupported baseline kind: ${derived.currentBaseline.kind}`);
            }

            if (status === 'PASSED' && active.startFingerprint
                && digestEqual(active.startFingerprint, diffInfo.patchSha256)) {
                return sendError(res, 400, 'DUAL_ACCEPTANCE_CORRECTION_NO_CHANGE',
                    'A successful acceptance correction must change the integrated workspace before it can supersede a failed review');
            }

            const summary = redactDiagnostic(
                failureSummary || (typeof params.summary === 'string' && params.summary.trim()
                    ? params.summary.trim()
                    : `Acceptance correction attempt ${active.attempt} ${status.toLowerCase()}`),
                { maxLength: 2048 }
            );
            authorityStore.append({
                schema_version: 2,
                type: 'acceptance.correction.completed',
                correction_id: active.correctionId,
                task_id: active.taskId,
                attempt: active.attempt,
                status,
                diff_fingerprint: diffInfo.patchSha256,
                summary,
            });

            if (status === 'PASSED' && active.startFingerprint && !digestEqual(active.startFingerprint, diffInfo.patchSha256)) {
                authorityStore.append({
                    schema_version: 2,
                    type: 'quality.generation.invalidated',
                    previous_fingerprint: active.startFingerprint,
                    new_fingerprint: diffInfo.patchSha256,
                    reason: `Acceptance correction ${active.correctionId} changed the integrated workspace`,
                });
            }

            return sendResult(res, 200, {
                completed: true,
                session_id: derived.sessionId,
                correction_id: active.correctionId,
                task_id: active.taskId,
                attempt: active.attempt,
                status,
                diff_fingerprint: diffInfo.patchSha256,
                summary,
            });
        } catch (error) {
            return sendError(res, 400, error.code || 'DUAL_ACCEPTANCE_CORRECTION_INVALID', error.message);
        }
    }

    async function handleGateDecide(params, res) {
        const gateId = typeof params.gate_id === 'string' ? params.gate_id : '';
        try {
            const gate = decideGate(authorityStore, { gateId, approve: params.approve === true,
                reason: params.reason, code: params.code });
            let applied = null;
            try {
                applied = gate.status === 'approved' ? await afterGateApproved(gate) : null;
            } catch (error) {
                // The person's decision is already durable; only applying it failed
                // (P7f: a coverage submission still in DRAFT). Never call that corruption.
                const cause = /^[A-Z][A-Z0-9_]{1,63}$/.test(error.code || '') ? error.code : 'APPLY_ERROR';
                return sendError(res, 409, 'DUAL_GATE_APPLY_FAILED',
                    `Decision for ${gate.gate_id} was recorded; applying it failed (${cause}): ${String(error.message).slice(0, 300)}`);
            }
            return sendResult(res, 200, { gate, ...(applied ? { applied } : {}) });
        } catch (error) {
            if (error instanceof DualApprovalGateError) return sendError(res, 409, error.code, error.message);
            return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', `Failed to record gate decision: ${error.message}`);
        }
    }

    function handleInbox(method, params, res) {
        try {
            if (method === 'inbox.post') {
                const { message, duplicate } = postMessage(authorityStore, { messageId: params.message_id, to: params.to, body: params.body,
                    via: params.via === 'cli' ? 'cli' : 'ui' });
                return sendResult(res, 200, { message_id: message.message_id, to: message.to, sequence: message.sequence, duplicate });
            }
            if (method === 'inbox.read') {
                const messages = unreadFor(authorityStore.derive(), params.to)
                    .map(({ message_id, to, body, posted_at }) => ({ message_id, to, body, posted_at }));
                return sendResult(res, 200, { to: params.to, messages });
            }
            const via = ['mcp', 'hook'].includes(params.via) ? params.via : null;
            if (!via || !Array.isArray(params.message_ids) || params.message_ids.length > 100) {
                return sendError(res, 400, 'DUAL_INBOX_INVALID', 'inbox.ack needs via (mcp|hook) and up to 100 message_ids');
            }
            const acked = ackMessages(authorityStore, { role: params.to, messageIds: params.message_ids, via });
            return sendResult(res, 200, { to: params.to, acked });
        } catch (err) {
            const status = err.code === 'DUAL_INBOX_CONFLICT' ? 409 : err.code === 'DUAL_INBOX_INVALID' ? 400 : 500;
            return sendError(res, status, err.code || 'DUAL_INBOX_FAILED', err.message);
        }
    }

    function handleSessionBlock(params, res) {
        let derived;
        try {
            derived = authorityStore.derive();
        } catch (err) {
            return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', `Failed to read authority store: ${err.message}`);
        }

        const reason = typeof params.reason === 'string' && params.reason.trim().length > 0
            ? params.reason.trim()
            : 'Session blocked by controller';
        const blockerCode = typeof params.blocker_code === 'string' && params.blocker_code.trim().length > 0
            ? params.blocker_code.trim()
            : (typeof params.blockerCode === 'string' && params.blockerCode.trim().length > 0 ? params.blockerCode.trim() : 'TERMINAL_FAILURE');

        if (derived.sessionState === 'BLOCKED') {
            return sendResult(res, 200, {
                blocked: true,
                session_id: derived.sessionId,
                session_state: 'BLOCKED',
                reason: derived.blocked?.reason || reason,
                blocker_code: derived.blocked?.blockerCode || blockerCode,
            });
        }

        if (derived.sessionState === 'VERIFIED') {
            return sendError(res, 409, 'DUAL_SESSION_VERIFIED', 'Cannot block an already verified session');
        }

        // P8 LANDING-4: the controller blocked a session ten minutes into a review whose
        // worker still held its lease; BLOCKED is terminal, so the attempt was lost. While
        // a lease is active the run is still owned: the turn watchdog, the daemon's I/O
        // watchdog or the lease expiry settle it into a classified failure first.
        const activeLeases = Object.values(derived.leases || {}).filter((lease) => lease && lease.status === 'active');
        if (activeLeases.length > 0) {
            return sendError(res, 409, 'DUAL_SESSION_BLOCK_LEASE_ACTIVE',
                `Cannot block while ${[...new Set(activeLeases.map((lease) => lease.task_id))].join(', ')} holds an active lease; `
                + 'wait for it to settle (watchdog or lease expiry) and tell the user what you see', {
                    active_tasks: [...new Set(activeLeases.map((lease) => lease.task_id))] });
        }

        try {
            authorityStore.append({
                schema_version: 2,
                type: 'session.blocked',
                from_state: derived.sessionState,
                to_state: 'BLOCKED',
                reason,
                blocker_code: blockerCode,
            });
        } catch (err) {
            return sendError(res, 400, err.code || 'DUAL_SESSION_BLOCK_FAILED', `Failed to block session: ${err.message}`);
        }

        return sendResult(res, 200, {
            blocked: true,
            session_id: derived.sessionId,
            session_state: 'BLOCKED',
            reason,
            blocker_code: blockerCode,
        });
    }

    // omni-p8-test LANDING-4: the controller blocked a session as budget-exhausted
    // because an omni bug refused a valid correction, and BLOCKED had no way back.
    // Only a block taken during execution returns, to EXECUTING, with no lease
    // active, bound to the block it lifts; the tasks keep their history.
    // omni-p8-test LANDING-4: after seven attempts one task's replayed history
    // (previous attempts, per-lease executions) pushed status past the client's
    // 64 KiB cap, and the controller could no longer read it. Status clients
    // never read that history (the daemon replays the ledger itself), so status
    // carries a compact summary of it instead.
    function statusTasks(tasks) {
        return Object.fromEntries(Object.entries(tasks || {}).map(([id, task]) => {
            const { previousAttempts, executions, ...rest } = task || {};
            return [id, { ...rest,
                previous_attempts: (previousAttempts || []).map((item) => ({ attempt: item.outcome?.attempt ?? null,
                    status: item.outcome?.status ?? null, code: item.outcome?.code ?? null })),
                execution_count: Object.keys(executions || {}).length }];
        }));
    }

    function handleSessionUnblock(params, res) {
        let derived;
        try {
            derived = authorityStore.derive();
        } catch (err) {
            return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', `Failed to read authority store: ${err.message}`);
        }
        const reason = typeof params.reason === 'string' ? params.reason.trim() : '';
        if (!reason) return sendError(res, 400, 'DUAL_UNBLOCK_INVALID', 'Unblock needs a reason');
        if (derived.sessionState !== 'BLOCKED') {
            return sendError(res, 409, 'DUAL_SESSION_NOT_BLOCKED', `Session is ${derived.sessionState}, not BLOCKED`);
        }
        if (derived.blocked?.fromState !== 'EXECUTING') {
            return sendError(res, 409, 'DUAL_UNBLOCK_UNSUPPORTED',
                `Only a block taken while EXECUTING can be lifted; this one came from ${derived.blocked?.fromState}`);
        }
        if (params.blocker_code !== derived.blocked.blockerCode) {
            return sendError(res, 409, 'DUAL_UNBLOCK_STALE', 'Unblock must name the current blocker code');
        }
        const activeLeases = Object.values(derived.leases || {}).filter((lease) => lease && lease.status === 'active');
        if (activeLeases.length > 0) {
            return sendError(res, 409, 'DUAL_UNBLOCK_LEASE_ACTIVE', 'Cannot unblock while a task holds an active lease');
        }
        try {
            authorityStore.append({ schema_version: 2, type: 'session.unblocked', from_state: 'BLOCKED', to_state: 'EXECUTING',
                blocker_code: derived.blocked.blockerCode, reason: reason.slice(0, 2048), approved_by: 'user' });
        } catch (err) {
            return sendError(res, 400, err.code || 'DUAL_UNBLOCK_FAILED', `Failed to unblock session: ${err.message}`);
        }
        return sendResult(res, 200, { unblocked: true, session_id: derived.sessionId, session_state: 'EXECUTING',
            lifted_blocker_code: derived.blocked.blockerCode });
    }

    function handleSessionBegin(params, res) {
        if (!params.workspace_root || typeof params.workspace_root !== 'string' || params.workspace_root.trim().length === 0) {
            return sendError(
                res,
                403,
                'DUAL_WORKSPACE_MISMATCH',
                'workspace_root is required'
            );
        }

        let candidateRoot;
        try {
            candidateRoot = fsImpl.realpathSync?.native
                ? fsImpl.realpathSync.native(params.workspace_root)
                : (fsImpl.realpathSync ? fsImpl.realpathSync(params.workspace_root) : path.resolve(params.workspace_root));
        } catch {
            candidateRoot = path.resolve(params.workspace_root);
        }

        if (candidateRoot !== canonicalWorkspaceRoot) {
            return sendError(
                res,
                403,
                'DUAL_WORKSPACE_MISMATCH',
                `Workspace root mismatch: expected ${canonicalWorkspaceRoot}, got ${params.workspace_root}`
            );
        }

        let derived;
        try {
            derived = authorityStore.derive();
        } catch (err) {
            return sendError(
                res,
                500,
                'DUAL_INTEGRITY_CORRUPT',
                `Failed to read authority store: ${err.message}`
            );
        }

        let normalizedBaseline;
        let capturedSnapshot = null;
        if (params.expected_baseline || params.expected_base_commit || (params.kind && params.id)) {
            try {
                normalizedBaseline = normalizeBaselineCorrelation(params);
            } catch (err) {
                return sendError(
                    res,
                    400,
                    'DUAL_BASELINE_INVALID',
                    `Invalid baseline correlation: ${err.message}`
                );
            }
            if (normalizedBaseline.kind === 'snapshot') {
                try {
                    const { baseline: snapshotBaseline } = configuredSnapshotBaseline();
                    capturedSnapshot = snapshotBaseline.capture();
                    if (capturedSnapshot.identity.id !== normalizedBaseline.id) {
                        return sendError(
                            res,
                            400,
                            'DUAL_BASELINE_INVALID',
                            `Captured snapshot root hash (${capturedSnapshot.identity.id}) does not match expected_baseline (${normalizedBaseline.id})`
                        );
                    }
                } catch (err) {
                    return sendError(
                        res,
                        500,
                        'DUAL_BASELINE_CAPTURE_FAILED',
                        `Failed to capture baseline: ${err.message}`
                    );
                }
            }
        } else {
            try {
                const backend = detectBaselineBackend(canonicalWorkspaceRoot);
                if (backend === 'git') {
                    const gitBaseline = createGitBaseline({ root: canonicalWorkspaceRoot });
                    normalizedBaseline = gitBaseline.capture();
                } else {
                    const { baseline: snapshotBaseline } = configuredSnapshotBaseline();
                    capturedSnapshot = snapshotBaseline.capture();
                    normalizedBaseline = capturedSnapshot.identity;
                }
            } catch (err) {
                return sendError(
                    res,
                    500,
                    'DUAL_BASELINE_CAPTURE_FAILED',
                    `Failed to capture baseline: ${err.message}`
                );
            }
        }

        let requestedSessionId = params.session_id;
        const requestedMode = params.mode || 'auto';

        // Case 1: Session not yet initialized
        if (!derived.sessionId) {
            // For snapshot baseline: atomically persist initial snapshot before appending session.created
            if (normalizedBaseline.kind === 'snapshot') {
                const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
                const initialSnapPath = path.join(authorityDir, 'initial-snapshot.json');

                if (fsImpl.existsSync(initialSnapPath)) {
                    let existingInitial;
                    try {
                        existingInitial = readInitialSnapshot({
                            authorityDir,
                            workspaceId,
                            workspaceRoot: canonicalWorkspaceRoot,
                            fsImpl,
                            cryptoImpl,
                        });
                    } catch (err) {
                        return sendError(
                            res,
                            409,
                            'DUAL_SNAPSHOT_CONFLICT',
                            `Existing initial-snapshot.json is invalid/conflicting: ${err.message}`
                        );
                    }

                    if (existingInitial.identity.id !== capturedSnapshot.identity.id) {
                        return sendError(
                            res,
                            409,
                            'DUAL_SNAPSHOT_CONFLICT',
                            'Workspace source changed relative to existing initial snapshot'
                        );
                    }

                    if (requestedSessionId && requestedSessionId !== existingInitial.session_id) {
                        return sendError(
                            res,
                            409,
                            'DUAL_SNAPSHOT_CONFLICT',
                            `Requested session_id '${requestedSessionId}' conflicts with existing initial snapshot session '${existingInitial.session_id}'`
                        );
                    }

                    // Recover exact persisted session ID
                    requestedSessionId = existingInitial.session_id;
                } else {
                    if (!requestedSessionId) {
                        requestedSessionId = crypto.randomUUID();
                    }
                }

                try {
                    writeInitialSnapshot({
                        authorityDir,
                        sessionId: requestedSessionId,
                        workspaceId,
                        workspaceRoot: canonicalWorkspaceRoot,
                        identity: capturedSnapshot.identity,
                        manifest: capturedSnapshot.manifest,
                        fsImpl,
                        cryptoImpl,
                    });
                } catch (err) {
                    return sendError(
                        res,
                        err.code === 'DUAL_SNAPSHOT_CONFLICT' ? 409 : 500,
                        err.code || 'DUAL_SNAPSHOT_WRITE_FAILED',
                        `Failed to write initial snapshot: ${err.message}`
                    );
                }
            } else {
                if (!requestedSessionId) {
                    requestedSessionId = crypto.randomUUID();
                }
            }

            const eventPayload = {
                schema_version: 2,
                type: 'session.created',
                state: 'DISCOVERED',
                workspace_root: canonicalWorkspaceRoot,
                mode: requestedMode,
                workspace_id: workspaceId,
                session_id: requestedSessionId,
                plan_revision: 1,
                expected_baseline: normalizedBaseline,
            };

            let created;
            try {
                created = authorityStore.append(eventPayload);
            } catch (err) {
                return sendError(
                    res,
                    500,
                    'DUAL_INTEGRITY_CORRUPT',
                    `Failed to append session.created: ${err.message}`
                );
            }

            return sendResult(res, 200, {
                session_id: created.session_id,
                state: created.state,
                session_state: created.state,
                workspace_id: created.workspace_id,
                workspace_root: created.workspace_root,
                expected_baseline: created.expected_baseline,
                baseline: created.expected_baseline,
                plan_revision: created.plan_revision,
            });
        }

        // Case 2: Session already initialized -> Idempotency or Conflict check
        if (normalizedBaseline.kind === 'snapshot') {
            const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
            try {
                readInitialSnapshot({
                    authorityDir,
                    sessionId: derived.sessionId,
                    workspaceId: derived.workspaceId,
                    workspaceRoot: canonicalWorkspaceRoot,
                    fsImpl,
                    cryptoImpl,
                });
            } catch (err) {
                return sendError(
                    res,
                    409,
                    'DUAL_SNAPSHOT_CONFLICT',
                    `Persisted initial-snapshot.json is corrupted or invalid: ${err.message}`
                );
            }
        }

        const isMatch =
            (!params.session_id || params.session_id === derived.sessionId) &&
            candidateRoot === derived.workspaceRoot &&
            requestedMode === derived.mode &&
            normalizedBaseline.kind === derived.currentBaseline.kind &&
            normalizedBaseline.id === derived.currentBaseline.id;

        if (isMatch) {
            return sendResult(res, 200, {
                session_id: derived.sessionId,
                state: derived.sessionState,
                session_state: derived.sessionState,
                workspace_id: derived.workspaceId,
                workspace_root: derived.workspaceRoot,
                expected_baseline: derived.currentBaseline,
                baseline: derived.currentBaseline,
                plan_revision: derived.planRevision,
            });
        }

        return sendError(
            res,
            409,
            'DUAL_SESSION_CONFLICT',
            'Conflicting session already initialized with different parameters.'
        );
    }

    function handleSessionStatus(params, res) {
        let derived;
        let integrity;
        try {
            derived = authorityStore.derive();
            integrity = authorityStore.verifyIntegrity();
        } catch (err) {
            return sendError(
                res,
                500,
                'DUAL_INTEGRITY_CORRUPT',
                `Failed to query session status: ${err.message}`
            );
        }

        // Gate prompts need the complete approval map, without unrelated task history.
        if (params.projection === 'approvals') {
            return sendResult(res, 200, {
                session_id: derived.sessionId,
                approvals: derived.approvals || {},
            });
        }

        sendResult(res, 200, {
            session_id: derived.sessionId,
            workspace_id: derived.workspaceId,
            workspace_root: derived.workspaceRoot,
            state: derived.sessionState,
            session_state: derived.sessionState,
            plan_revision: derived.planRevision,
            current_baseline: derived.currentBaseline,
            plan: derived.plan,
            tasks: statusTasks(derived.tasks),
            leases: derived.leases,
            gates: derived.gates,
            awaiting_gate: awaitingGate(derived),
            approvals: derived.approvals || {},
            blocked: derived.blocked,
            receipt: derived.receipt,
            active_acceptance_correction: derived.activeAcceptanceCorrection || null,
            acceptance_corrections: derived.acceptanceCorrections || [],
            integrity,
            worker_running: isWorkerRunning,
            worker_start: workerStart,
        });
    }

    function coverageContext(params = {}) {
        const derived = authorityStore.derive();
        let revision = {};
        if (params.revision_id) {
            const candidate = derived.tasks[params.task_id]?.active_revision;
            if (candidate?.revision_id !== params.revision_id) throw new Error('Candidate changed');
            revision = { revision_id: candidate.revision_id, task_id: params.task_id, attempt: candidate.attempt,
                contract_digest: candidate.contract_sha256, plan: candidate.contract.candidate_plan };
        }
        const gate = inspectRuntimeCoverage(canonicalWorkspaceRoot, { derived, ...revision });
        return { derived, gate, context: { ...revision, plan: gate.plan, baseline: derived.currentBaseline,
            session_id: derived.sessionId, workspace: derived.workspaceId || workspaceId,
            reconnaissance_complete: gate.reconnaissance_complete !== false,
            reconnaissance_digest: gate.reconnaissance_digest } };
    }

    function handleCoverageInspect(params, res) {
        try {
            const { gate } = coverageContext(params);
            // Same payload powers terminal and MCP approval tables.
            return sendResult(res, 200, gate);
        } catch (error) { return sendError(res, 400, error.code || 'INVALID_COVERAGE', error.message); }
    }

    function handleCoverageApprove(params, res) {
        try {
            const { derived, context } = coverageContext(params);
            if (params.session_id !== derived.sessionId || params.workspace !== (derived.workspaceId || workspaceId)) {
                return sendError(res, 409, 'STALE_COVERAGE', 'Approval session_id or workspace does not match current authority; workspace is the workspace_id, not a path');
            }
            if (Object.values(derived.leases || {}).some(lease => lease.status === 'active' || lease.state === 'ACTIVE')) {
                return sendError(res, 409, 'COVERAGE_APPROVAL_CONFLICT', 'Approval requires released execution leases');
            }
            // Squad projects (H5, Q-P3-4): the agent only prepares the spec approval;
            // the submission waits under its digest until a person approves the gate.
            const submissionBytes = JSON.stringify(params);
            const digest = crypto.createHash('sha256').update(submissionBytes).digest('hex');
            const approval = requirePhaseApproval(authorityStore, canonicalWorkspaceRoot, { phase: 'spec',
                planRevision: derived.planRevision, digest,
                summary: `Duyệt spec coverage (${Array.isArray(params.decisions) ? params.decisions.length : 0} quyết định) trước khi lập plan` });
            if (!approval.approved) {
                writePendingSpecSubmission(digest, submissionBytes);
                return sendResult(res, 200, { approved: false, status: approval.rejected ? 'REJECTED' : 'AWAITING_HUMAN_APPROVAL',
                    gate: { gate_id: approval.gate.gate_id, digest, summary: approval.gate.summary,
                        ...(approval.rejected ? { reason: approval.gate.reason } : { how: howToApprove(approval.gate) }) } });
            }
            const result = new CoverageStore(canonicalWorkspaceRoot).approve(params, context);
            return sendResult(res, 200, result);
        } catch (error) { return sendError(res, 409, error.code || 'INVALID_APPROVAL', error.message); }
    }

    const pendingSpecPath = (digest) => path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-gates', `spec-${digest}.json`);
    function writePendingSpecSubmission(digest, bytes) {
        fs.mkdirSync(path.dirname(pendingSpecPath(digest)), { recursive: true });
        try { fs.writeFileSync(pendingSpecPath(digest), bytes, { flag: 'wx' }); }
        catch (error) { if (error.code !== 'EEXIST') throw error; }
    }

    // After a person approves: apply exactly the submission they saw, or start
    // the worker the plan gate was holding back.
    async function afterGateApproved(gate) {
        if (gate.phase === 'spec') {
            const bytes = fs.readFileSync(pendingSpecPath(gate.digest), 'utf8');
            if (crypto.createHash('sha256').update(bytes).digest('hex') !== gate.digest) {
                throw Object.assign(new Error('Pending spec submission changed after it was requested'), { code: 'STALE_COVERAGE' });
            }
            const submission = JSON.parse(bytes);
            return new CoverageStore(canonicalWorkspaceRoot).approve(submission, coverageContext(submission).context);
        }
        if (gate.phase === 'plan') await dispatchWorker(authorityStore.derive(), {});
        return null;
    }

    async function handlePlanRegister(params, res) {
        if (!params.session_id || typeof params.session_id !== 'string') {
            return sendError(res, 400, 'DUAL_SESSION_REQUIRED', 'session_id is required for plan.register');
        }
        if (!params.plan_path || typeof params.plan_path !== 'string') {
            return sendError(res, 400, 'DUAL_CONTRACT_INVALID', 'plan_path is required');
        }
        if (!params.plan_sha256 || typeof params.plan_sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(params.plan_sha256)) {
            return sendError(res, 400, 'DUAL_CONTRACT_INVALID', 'plan_sha256 must be a 64-hex string');
        }
        if (!Array.isArray(params.tasks) || params.tasks.length === 0) {
            return sendError(res, 400, 'DUAL_CONTRACT_INVALID', 'tasks must be a non-empty array');
        }
        // In a squad project every worker result waits at the integrate gate, which only
        // isolated tasks reach: a shared worker task would edit the source without it.
        const sharedWorkerTasks = params.tasks.filter((task) => task && normalizePlanOwner(task.owner) === 'agy' && task.execution_mode !== 'isolated');
        if (sharedWorkerTasks.length && fsImpl.existsSync(path.join(canonicalWorkspaceRoot, '.omni', 'squad', 'pipeline.yaml'))) {
            return sendError(res, 400, 'SQUAD_WORKER_TASK_NOT_ISOLATED',
                `With a squad pipeline every worker task runs isolated, so its result waits for the integrate gate. Set execution_mode "isolated" or give the task to the orchestrator: ${sharedWorkerTasks.map((task) => task.task_id).join(', ')}`);
        }
        const planRevision = typeof params.plan_revision === 'number' && Number.isInteger(params.plan_revision) && params.plan_revision > 0
            ? params.plan_revision
            : 1;

        let derived;
        try {
            derived = authorityStore.derive();
        } catch (err) {
            return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', `Failed to read authority store: ${err.message}`);
        }

        if (!derived.sessionId) {
            return sendError(res, 400, 'DUAL_SESSION_NOT_FOUND', 'No session initialized');
        }

        if (!derived.plan && params.acceptance_policy === undefined) {
            return sendError(res, 400, 'DUAL_ACCEPTANCE_POLICY_REQUIRED',
                'A new plan registration requires an explicit persisted acceptance_policy');
        }

        let verifiedPlan;
        try {
            verifiedPlan = await planArtifactVerifier(canonicalWorkspaceRoot, params, { fsImpl, cryptoImpl });
        } catch (err) {
            const code = err && typeof err.code === 'string' ? err.code : 'DUAL_PLAN_INVALID';
            const message = code === 'DUAL_PLAN_HASH_MISMATCH'
                ? 'plan_sha256 does not match the current plan artifact'
                : 'plan_path must reference a readable repository file';
            return sendError(res, 400, code, message);
        }
        if (verifiedPlan.manifest?.schema_version === 2 &&
            (require('./spec-coverage').digest(params.tasks) !== require('./spec-coverage').digest(verifiedPlan.manifest.tasks)
             || planRevision !== verifiedPlan.manifest.plan_revision)) {
            return sendError(res, 400, 'DUAL_PLAN_INVALID', 'V2 registration must match the manifest task graph and revision');
        }
        params.plan_path = verifiedPlan.plan_path;
        params.plan_sha256 = verifiedPlan.plan_sha256;

        // Validate policy syntax and task provenance before capability preflight
        // can append anything to the session ledger. The policy is immutable once
        // plan.registered is written, so malformed input must be side-effect free.
        if (params.acceptance_policy !== undefined) {
            try {
                validateAcceptancePolicy(params.acceptance_policy, {
                    taskIds: params.tasks.map((task) => task && task.task_id).filter(Boolean),
                });
            } catch (error) {
                return sendError(res, 400, error.code || 'DUAL_PLAN_INVALID', `Acceptance policy is invalid: ${error.message}`);
            }
        }

        const setupReadiness = evaluateSetupReadiness(canonicalWorkspaceRoot, { fsImpl });
        if (!setupReadiness.ready) {
            return sendError(
                res,
                409,
                'DUAL_SETUP_REQUIRED',
                `Typed setup is not ready (${setupReadiness.code}): ${setupReadiness.reason}. Run omni dual setup run and retry plan registration.`,
                {
                    setup_code: setupReadiness.code,
                    manifest_sha256: setupReadiness.manifest_sha256,
                    action_count: setupReadiness.action_count,
                }
            );
        }

        // Idempotent retry check: if already registered with matching plan and tasks
        let candidatePolicySha = null;
        if (params.acceptance_policy) {
            try { candidatePolicySha = hashAcceptancePolicy(params.acceptance_policy); } catch {}
        }
        const currentPolicySha = derived.plan ? (derived.plan.acceptance_policy_sha256 || null) : null;
        if (
            derived.plan &&
            derived.plan.plan_sha256 === params.plan_sha256 &&
            derived.plan.total_tasks === params.tasks.length &&
            derived.planRevision === planRevision &&
            currentPolicySha === candidatePolicySha
        ) {
            return sendResult(res, 200, {
                session_id: derived.sessionId,
                state: derived.sessionState,
                session_state: derived.sessionState,
                plan_revision: derived.planRevision,
                total_tasks: derived.plan.total_tasks,
                tasks: Object.values(derived.tasks || {}),
                registered: true,
            });
        }

        if (params.acceptance_policy === undefined) {
            return sendError(res, 400, 'DUAL_ACCEPTANCE_POLICY_REQUIRED',
                'A new plan registration requires an explicit persisted acceptance_policy');
        }

        if (derived.sessionState === 'BLOCKED') {
            return sendError(res, 400, 'DUAL_SESSION_BLOCKED', 'Session is in BLOCKED state');
        }

        const agyTasks = params.tasks.filter((task) => planTaskOwner(task) === 'agy');
        const preflightTask = agyTasks[0];
        const preflightOptions = {
            ...options,
            provider: preflightTask ? 'agy' : 'codex',
            ...(preflightTask ? {
                ...(preflightTask.worker ? { worker: preflightTask.worker } : {}),
                workerModel: resolveConfiguredWorkerModel(canonicalWorkspaceRoot, { ...options, worker: preflightTask.worker, workerModel: preflightTask.model || options.workerModel }),
                workerEffort: resolveConfiguredWorkerEffort(canonicalWorkspaceRoot, { ...options, worker: preflightTask.worker, workerEffort: preflightTask.effort || options.workerEffort }),
            } : {}),
        };

        // If session is still in DISCOVERED, run real / injected capability preflight
        if (derived.sessionState === 'DISCOVERED') {
            let preflightStart;
            try {
                preflightStart = authorityStore.derive();
            } catch (err) {
                return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', `Failed to read authority store: ${err.message}`);
            }
            const preflightStartCheck = inspectFreshDiscoveredPreflight(preflightStart, authorityStore);
            if (preflightStartCheck.integrityError) {
                return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', 'Failed to inspect authority before capability preflight.');
            }
            if (!samePreflightAuthorityVersion(derived, preflightStart) || !preflightStartCheck.fresh) {
                return sendError(
                    res,
                    409,
                    'DUAL_TRANSITION_INVALID',
                    'Session authority changed before capability preflight; inspect the current session state and retry plan registration.'
                );
            }

            const preflightFn = typeof effectivePreflight === 'function' ? effectivePreflight : runCapabilityPreflight;
            let capResult;
            let preflightError = null;
            try {
                capResult = await preflightFn(canonicalWorkspaceRoot, {
                    authorityStore,
                    fsImpl,
                    ...preflightOptions,
                });
            } catch (err) {
                preflightError = err;
            }

            if (preflightError) {
                let latest;
                try {
                    latest = authorityStore.derive();
                } catch {
                    return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', 'Failed to recheck authority after capability preflight.');
                }
                if (!samePreflightAuthorityVersion(preflightStart, latest)) {
                    return sendError(
                        res,
                        409,
                        'DUAL_TRANSITION_INVALID',
                        'Session authority changed while capability preflight was running; inspect the current session state before retrying.'
                    );
                }

                const retryableProbeCode = getRetryableCapabilityPreflightCode(preflightError);
                const latestCheck = inspectFreshDiscoveredPreflight(latest, authorityStore);
                if (latestCheck.integrityError) {
                    return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', 'Failed to inspect authority after capability preflight.');
                }
                if (retryableProbeCode && latestCheck.fresh) {
                    return sendError(
                        res,
                        503,
                        'DUAL_CAPABILITY_RETRYABLE',
                        'Capability availability probe could not start because local process resources are temporarily unavailable; retry plan registration.',
                        { probe_code: retryableProbeCode }
                    );
                }

                capResult = {
                    status: 'BLOCKED',
                    to_state: 'BLOCKED',
                    checks: [
                        { name: 'preflight_exception', status: 'BLOCKED', reason: 'Capability preflight failed with an unclassified error' },
                    ],
                };
            }

            if (capResult && capResult.status === 'PASSED') {
                const targetWorkerModel = resolveConfiguredWorkerModel(canonicalWorkspaceRoot, preflightOptions);
                const validation = validateCapabilityResult(capResult, targetWorkerModel, { provider: preflightOptions.provider });
                if (!validation.valid) {
                    capResult = {
                        status: 'BLOCKED',
                        to_state: 'BLOCKED',
                        checks: [{
                            name: 'agy_cli_and_model',
                            status: 'BLOCKED',
                            reason: validation.reason,
                        }],
                        details: {},
                    };
                }
            }

            // SPEC-SQUAD-P5 §3: every other named worker of the plan proves its own CLI and model.
            if (capResult && capResult.status === 'PASSED') {
                const workers = {};
                for (const workerId of [...new Set(agyTasks.map((task) => task.worker).filter((id) => id && id !== preflightTask.worker))]) {
                    if (!boundWorker(canonicalWorkspaceRoot, workerId)) continue; // registration rejects it below
                    const workerTask = agyTasks.find((task) => task.worker === workerId);
                    const workerOptions = { ...options, provider: 'agy', worker: workerId,
                        workerModel: resolveConfiguredWorkerModel(canonicalWorkspaceRoot, { ...options, worker: workerId, workerModel: workerTask.model }),
                        workerEffort: resolveConfiguredWorkerEffort(canonicalWorkspaceRoot, { ...options, worker: workerId, workerEffort: workerTask.effort }) };
                    let workerResult;
                    try { workerResult = await preflightFn(canonicalWorkspaceRoot, { authorityStore, fsImpl, ...workerOptions }); }
                    catch { workerResult = null; }
                    const valid = workerResult?.status === 'PASSED'
                        && validateCapabilityResult(workerResult, workerOptions.workerModel, { provider: 'agy' }).valid;
                    if (!valid) {
                        const reason = workerResult?.checks?.find((check) => check.status !== 'PASSED')?.reason || 'capability preflight failed';
                        capResult = { status: 'BLOCKED', to_state: 'BLOCKED', details: {},
                            checks: [{ name: 'agy_cli_and_model', status: 'BLOCKED', reason: `${workerId}: ${reason}` }] };
                        break;
                    }
                    workers[workerId] = { runtime: resolveConfiguredWorkerRuntime(canonicalWorkspaceRoot, { worker: workerId }),
                        version: workerResult.details.agy_version, model: workerResult.details.agy_model };
                }
                if (capResult.status === 'PASSED' && Object.keys(workers).length) capResult = { ...capResult, details: { ...capResult.details, workers } };
            }

            if (capResult.status !== 'PASSED') {
                const integrityCheck = Array.isArray(capResult.checks)
                    && capResult.checks.find((c) => c && c.name === 'authority_ledger_integrity');
                const isIntegrityBlocked = integrityCheck && integrityCheck.status === 'BLOCKED';

                if (!isIntegrityBlocked) {
                    const failureReason = (Array.isArray(capResult.checks)
                        && capResult.checks.find((c) => c.status !== 'PASSED')?.reason)
                        || 'Capability preflight checks failed';
                    return sendError(
                        res,
                        409,
                        'DUAL_CAPABILITY_BLOCKED',
                        'Capability preflight failed: ' + failureReason,
                        { checks: capResult.checks }
                    );
                }
            }

            try {
                authorityStore.append({
                    schema_version: 2,
                    type: 'capability.result',
                    from_state: 'DISCOVERED',
                    status: capResult.status,
                    checks: capResult.checks,
                    ...(capResult.details ? { details: capResult.details } : {}),
                    to_state: capResult.to_state,
                });
            } catch (err) {
                return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', `Failed to append capability.result: ${err.message}`);
            }

            derived = authorityStore.derive();
            if (derived.sessionState === 'BLOCKED') {
                const failureReason = capResult.checks.find((c) => c.status !== 'PASSED')?.reason || 'Capability preflight checks failed';
                return sendError(res, 400, 'DUAL_CAPABILITY_BLOCKED', `Capability preflight failed: ${failureReason}`);
            }
        }

        if (derived.sessionState !== 'CAPABILITY_SAFE') {
            return sendError(
                res,
                400,
                'DUAL_TRANSITION_INVALID',
                `Cannot register plan from session state ${derived.sessionState}`
            );
        }

        const registeredTasksMap = new Map();
        const planTasks = [];
        for (const t of params.tasks) {
            const allowedFiles = t.allowed_files || [];
            const owner = planTaskOwner(t);
            if (t.dependency_mode === 'npm-ci' && (t.execution_mode !== 'isolated'
                || allowedFiles.some((file) => ['package.json', 'package-lock.json'].includes(String(file).toLowerCase())))) {
                return sendError(res, 400, 'DUAL_PLAN_INVALID', 'Private npm-ci requires isolated execution and immutable package/lock inputs');
            }
            if (t.execution_mode === 'isolated' && owner !== 'agy') {
                return sendError(res, 400, 'DUAL_PLAN_INVALID', 'Isolated execution requires an eligible AGY worker slice');
            }
            if (t.depends_on?.length && t.execution_mode !== 'isolated') {
                return sendError(res, 400, 'DUAL_PLAN_INVALID', 'Dependencies require isolated worker execution');
            }

            if (owner === 'agy') {
                if (!Array.isArray(t.allowed_files) || t.allowed_files.length < 1 || t.allowed_files.length > 10) {
                    return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} must specify 1-10 allowed_files for AGY execution`);
                }
                for (const f of t.allowed_files) {
                    if (typeof f !== 'string' || !f.trim()) {
                        return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} contains invalid allowed_file`);
                    }
                    try {
                        normalizeRepoPath(workspaceRoot, f);
                    } catch (err) {
                        return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} allowed_file '${f}' is invalid: ${err.message}`);
                    }
                }
                if (!Array.isArray(t.deny_patterns)) {
                    return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} requires an explicit deny_patterns array for AGY execution`);
                }
                for (const p of t.deny_patterns) {
                    if (typeof p !== 'string') {
                        return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} contains invalid deny_pattern`);
                    }
                }
                if (!Array.isArray(t.validation_commands) || t.validation_commands.length === 0) {
                    return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} requires a non-empty validation_commands array for AGY execution`);
                }
                for (const cmd of t.validation_commands) {
                    if (!cmd || typeof cmd !== 'object' || typeof cmd.program !== 'string' || !cmd.program.trim()) {
                        return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} validation_command missing valid program`);
                    }
                    if (!Array.isArray(cmd.args) || !cmd.args.every(a => typeof a === 'string')) {
                        return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} validation_command missing string args array`);
                    }
                    if (typeof cmd.cwd !== 'string' || !cmd.cwd.trim()) {
                        return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} validation_command missing explicit repo-relative cwd`);
                    }
                    if (cmd.cwd !== '.') {
                        try {
                            normalizeRepoPath(workspaceRoot, cmd.cwd);
                        } catch (err) {
                            return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} validation_command invalid cwd '${cmd.cwd}': ${err.message}`);
                        }
                    }
                }
            }

            const taskObj = {
                task_id: t.task_id,
                title: t.title,
                owner,
                allowed_files: allowedFiles,
            };
            if (t.worker !== undefined) {
                // SPEC-SQUAD-P5 §3.1: a named worker must be bound, and only worker tasks name one.
                if (owner !== 'agy') return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} names a worker but is not a worker task`);
                if (!boundWorker(canonicalWorkspaceRoot, t.worker)) {
                    return sendError(res, 400, 'DUAL_PLAN_INVALID', `Task ${t.task_id} names ${t.worker}, which has no squad binding (omni squad setup --workers N)`);
                }
                taskObj.worker = t.worker;
            }
            if (owner === 'agy') {
                taskObj.model = resolveConfiguredWorkerModel(canonicalWorkspaceRoot, { ...options, worker: t.worker, workerModel: t.model || options.workerModel });
                taskObj.effort = resolveConfiguredWorkerEffort(canonicalWorkspaceRoot, { ...options, worker: t.worker, workerEffort: t.effort || options.workerEffort });
                const configError = workerConfigurationError(taskObj.model, taskObj.effort,
                    resolveConfiguredWorkerRuntime(canonicalWorkspaceRoot, { ...options, worker: t.worker }));
                if (configError) return sendError(res, 400, 'DUAL_WORKER_CONFIG_MISSING', configError);
            }
            if (t.decision_ids) taskObj.decision_ids = t.decision_ids;
            if (t.goal) taskObj.goal = t.goal;
            if (t.execution_mode !== undefined) taskObj.execution_mode = t.execution_mode;
            if (t.dependency_mode !== undefined) taskObj.dependency_mode = t.dependency_mode;
            if (t.depends_on !== undefined) taskObj.depends_on = t.depends_on;
            if (t.context_files !== undefined) taskObj.context_files = t.context_files;
            if (t.external_operations !== undefined) {
                const candidate = { ...t, owner, state: 'ROUTED' };
                if (t.owner !== 'codex' || !Array.isArray(t.external_operations) || t.external_operations.length > 20 ||
                    !t.external_operations.every((grant) => grant && exactExternalOperation(candidate, grant.tool_name, grant.tool_input))) {
                    return sendError(res, 400, 'DUAL_PLAN_INVALID', 'External operations require exact Codex/shared task grants');
                }
                taskObj.external_operations = t.external_operations;
            }
            if (t.category) taskObj.category = t.category.toLowerCase();
            if (t.complexity) taskObj.complexity = t.complexity.toLowerCase();
            if (t.risk) taskObj.risk = t.risk.toLowerCase();
            if (t.deny_patterns) taskObj.deny_patterns = t.deny_patterns;
            if (t.validation_commands) taskObj.validation_commands = t.validation_commands;
            if (t.behavior_commands !== undefined) taskObj.behavior_commands = t.behavior_commands;
            if (t.qc_evidence !== undefined) taskObj.qc_evidence = t.qc_evidence;

            registeredTasksMap.set(t.task_id, { ...t, owner, risk: t.risk ? t.risk.toLowerCase() : undefined });
            planTasks.push(taskObj);
        }

        if (planTasks.filter((task) => task.owner === 'agy').length > 1 && planTasks.some((task) => task.execution_mode !== 'isolated')) {
            return sendError(res, 400, 'DUAL_PLAN_INVALID', 'A Dual session supports at most one AGY task against its immutable baseline');
        }
        try { orderedTasks(planTasks); }
        catch (error) { return sendError(res, 400, 'DUAL_PLAN_INVALID', error.message); }

        let validatedAcceptancePolicy;
        let acceptancePolicySha256;
        if (params.acceptance_policy !== undefined) {
            try {
                const validation = validateAcceptancePolicy(params.acceptance_policy, {
                    taskIds: planTasks.map((task) => task.task_id),
                });
                validatedAcceptancePolicy = validation.policy;
                acceptancePolicySha256 = hashAcceptancePolicy(validatedAcceptancePolicy);
            } catch (error) {
                return sendError(res, 400, error.code || 'DUAL_PLAN_INVALID', `Acceptance policy is invalid: ${error.message}`);
            }
        }

        try {
            authorityStore.append({
                schema_version: 2,
                type: 'plan.registered',
                from_state: 'INTERVIEWING',
                to_state: 'PLANNED',
                plan_path: params.plan_path,
                plan_sha256: params.plan_sha256,
                total_tasks: planTasks.length,
                ...(verifiedPlan.manifest?.schema_version === 2 ? { plan_schema_version: 2, coverage: verifiedPlan.manifest.coverage } : {}),
                tasks: planTasks,
                ...(validatedAcceptancePolicy ? {
                    acceptance_policy: validatedAcceptancePolicy,
                    acceptance_policy_sha256: acceptancePolicySha256,
                } : {}),
            });

            for (const t of planTasks) {
                const isAgy = t.owner === 'agy';
                authorityStore.append({
                    schema_version: 2,
                    type: 'task.routed',
                    task_id: t.task_id,
                    owner: t.owner,
                    authority_state: 'ROUTED',
                    model: isAgy ? t.model : null,
                    effort: isAgy ? t.effort : null,
                    token_budget: null,
                    allowed_files: t.allowed_files || [],
                    reason: isAgy ? 'Eligible implementation task routed to AGY' : 'Codex architecture/risk ownership',
                });
            }
        } catch (err) {
            return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', `Failed to append plan registration: ${err.message}`);
        }

        derived = authorityStore.derive();

        return sendResult(res, 200, {
            session_id: derived.sessionId,
            state: derived.sessionState,
            session_state: derived.sessionState,
            plan_revision: derived.planRevision,
            total_tasks: planTasks.length,
            tasks: Object.values(derived.tasks || {}),
            registered: true,
        });
    }

    let isWorkerRunning = false;
    let isReviewerRunning = false;
    let workerDrain = Promise.resolve();
    let reviewerDrain = Promise.resolve();

    // SPEC-SQUAD-P5 §2: with a bound reviewer, every released isolated attempt gets
    // one pushed read-only review. NEEDS_FIX within budget re-dispatches the worker.
    function boundReviewer() {
        try { return reviewerConfig(canonicalWorkspaceRoot); } catch (error) {
            logDaemonDiagnostic('reviewer.config.invalid', { code: error.code || 'DUAL_REVIEWER_CONFIG_INVALID' });
            return null;
        }
    }

    async function runPendingReviews() {
        let config = boundReviewer();
        if (isStopped || !config || isReviewerRunning) return;
        isReviewerRunning = true;
        let resolveReviewerDrain;
        reviewerDrain = new Promise(resolve => { resolveReviewerDrain = resolve; });
        const corrections = [];
        const tried = new Set();
        try {
            for (;;) {
                if (isStopped) break;
                const derived = authorityStore.derive();
                if (derived.sessionState !== 'EXECUTING') break;
                const taskId = Object.keys(derived.tasks).find((id) => !tried.has(id)
                    && derived.tasks[id].execution_mode === 'isolated' && needsReview(derived.tasks[id])
                    && !reviewBudgetExhausted(derived.tasks[id], config));
                if (!taskId) break;
                tried.add(taskId);
                // M3: a reviewer model change takes effect at the next review; reviews run one at a time.
                try {
                    const changed = bindingChanges && await bindingChanges.beforeReview({ authorityStore, taskId });
                    if (changed?.status === 'applied') {
                        logDaemonDiagnostic('binding.change.applied', { role: 'reviewer', model: changed.change.to.model });
                        config = boundReviewer() || config;
                    }
                } catch (error) {
                    logDaemonDiagnostic('binding.change.failed', { role: 'reviewer', code: error.code || 'BINDING_CHANGE_FAILED' });
                }
                // options.runReviewerQc: test seam, so no test ever spawns a real reviewer CLI.
                const result = await (options.runReviewerQc || runReviewerQc)({ workspaceRoot: canonicalWorkspaceRoot, authorityStore,
                    taskId, config, signal: shutdownController.signal });
                if (isStopped) break;
                logDaemonDiagnostic('reviewer.qc', { task_id: taskId, status: result.status, attempt: result.attempt,
                    verdict: result.verdict?.recommendation, code: result.code });
                if (result.status !== 'COMPLETED' || result.verdict.recommendation === 'APPROVE') continue;
                const settled = settleReviewVerdict({ workspaceRoot: canonicalWorkspaceRoot, authorityStore, taskId,
                    verdict: result.verdict, attempt: result.attempt, config });
                logDaemonDiagnostic('reviewer.qc.settled', { task_id: taskId, status: settled.status, reason: settled.reason });
                if (settled.status === 'CORRECTING') corrections.push(taskId);
            }
        } catch (error) {
            logDaemonDiagnostic('reviewer.qc.failed', { code: error.code || 'DUAL_REVIEW_FAILED', message: redactDiagnostic(error.message || String(error)) });
        } finally {
            isReviewerRunning = false;
            resolveReviewerDrain();
        }
        for (const taskId of corrections) await dispatchWorker(authorityStore.derive(), { task_id: taskId });
    }
    let workerStart = null;

    let contextReconciliationQueued = false;
    function scheduleContextReconciliation() {
        if (contextReconciliationQueued) return;
        contextReconciliationQueued = true;
        setImmediate(async () => {
            contextReconciliationQueued = false;
            if (isStopped || isWorkerRunning || !effectiveOrchestrator?.runTask) return;
            try {
                require('./task-revision').reconcileRevisionAuthority({ workspaceRoot: canonicalWorkspaceRoot, authorityStore });
                const current = authorityStore.derive();
                for (const [taskId, task] of Object.entries(current.tasks)) {
                    const candidate = task.active_revision;
                    if (candidate && ['EXECUTING', 'WAITING_CONTEXT'].includes(candidate.state)) {
                        const scoped = authorityStore.forRevision(taskId, candidate.revision_id);
                        if (candidate.contextDispatch?.status === 'claimed') {
                            let alive = true;
                            try { process.kill(candidate.contextDispatch.controller_pid, 0); }
                            catch (error) { if (error.code === 'ESRCH') alive = false; }
                            if (alive) continue;
                            scoped.append({ schema_version: 2, type: 'task.context.dispatch.settled',
                                task_id: taskId, execution_id: candidate.contextDispatch.execution_id, status: 'abandoned' });
                        }
                        const now = authorityStore.derive();
                        const checkpoint = continuationCheckpoint(now, taskId, { revision_id: candidate.revision_id });
                        const claim = now.tasks[taskId].active_revision?.contextDispatch;
                        if (checkpoint.status === 'EVALUATE_CONTEXT'
                            && (claim?.status === 'abandoned' || JSON.stringify(claim?.reply_ids) !== JSON.stringify(checkpoint.reply_ids))) {
                            await dispatchWorker(now, { task_id: taskId, revision_id: candidate.revision_id });
                            break;
                        }
                        continue;
                    }
                    if (!task.waitingContext || task.execution_mode !== 'isolated') continue;
                    if (task.contextDispatch?.status === 'claimed') {
                        // The daemon lock excludes another controller. A live owner is
                        // deliberately left for reconciliation rather than lease stealing.
                        let alive = true;
                        try { process.kill(task.contextDispatch.controller_pid, 0); }
                        catch (error) { if (error.code === 'ESRCH') alive = false; }
                        if (!alive) authorityStore.append({ schema_version: 2, type: 'task.context.dispatch.settled',
                            task_id: taskId, execution_id: task.contextDispatch.execution_id, status: 'abandoned' });
                        else continue;
                    }
                    const now = authorityStore.derive();
                    const checkpoint = continuationCheckpoint(now, taskId);
                    if (checkpoint.status !== 'EVALUATE_CONTEXT'
                        || (JSON.stringify(now.tasks[taskId].contextDispatch?.reply_ids) === JSON.stringify(checkpoint.reply_ids)
                            && !contextUndelivered(now.tasks[taskId]))) continue;
                    await dispatchWorker(now, { task_id: taskId });
                    break;
                }
            } catch (error) {
                workerStart = { state: 'failed', error: { code: error.code || 'DUAL_CONTEXT_RECONCILIATION_REQUIRED',
                    message: redactDiagnostic(error.message || String(error)) } };
            }
        });
    }

    async function dispatchWorker(derived, params) {
        if (isStopped) return;
        if (params.revision_id) logDaemonDiagnostic('revision.dispatch.called', {
            task_id: params.task_id, revision_id: params.revision_id });
        if ((derived.sessionState === 'PLANNED' || derived.sessionState === 'EXECUTING'
            || (derived.sessionState === 'ACCEPTANCE' && params.revision_id)) && !isWorkerRunning) {
            if (effectiveOrchestrator && typeof effectiveOrchestrator.runTask === 'function') {
                // SPEC-SQUAD-P3 §5.2: with a squad pipeline, no task runs until the plan
                // revision it belongs to is approved (or AUTO skips an auto_ok gate).
                if (!params.revision_id && derived.plan?.plan_sha256) {
                    const approval = requirePhaseApproval(authorityStore, canonicalWorkspaceRoot, { phase: 'plan',
                        planRevision: derived.planRevision, digest: derived.plan.plan_sha256,
                        summary: `Duyệt plan r${derived.planRevision}: ${derived.plan.total_tasks ?? '?'} task (${derived.plan.plan_path})` });
                    if (!approval.approved) {
                        workerStart = { state: 'awaiting_approval', session_id: derived.sessionId, gate_id: approval.gate.gate_id };
                        return;
                    }
                }
                isWorkerRunning = true;
                let resolveWorkerDrain;
                workerDrain = new Promise(resolve => { resolveWorkerDrain = resolve; });
                workerStart = { state: 'scheduled', session_id: derived.sessionId,
                    task_id: params.task_id || null };
                setImmediate(async () => {
                    try {
                        if (isStopped) return;
                        // Extract registered tasks from plan.registered events to preserve rich metadata
                        const events = authorityStore.readEvents();
                        const planReg = events.find(e => e.type === 'plan.registered');
                        const registeredTasksMap = new Map();
                        if (planReg && Array.isArray(planReg.tasks)) {
                            for (const pt of planReg.tasks) {
                                registeredTasksMap.set(pt.task_id, pt);
                            }
                        }

                        derived = authorityStore.derive();
                        const enrichedTasks = {};
                        for (const [tid, t] of Object.entries(derived.tasks || {})) {
                            if (params.task_id !== undefined && tid !== params.task_id) continue;
                            const reg = registeredTasksMap.get(tid) || {};
                            enrichedTasks[tid] = { ...reg, ...t };
                        }

                        const enrichedDerived = {
                            ...derived,
                            tasks: enrichedTasks,
                        };

                        if (params.revision_id) {
                            const candidate = authorityStore.derive().tasks[params.task_id]?.active_revision;
                            const checkpoint = continuationCheckpoint(authorityStore.derive(), params.task_id, { revision_id: params.revision_id });
                            if (!['START', 'EVALUATE_CONTEXT'].includes(checkpoint.status)) {
                                workerStart = { state: checkpoint.status === 'WAITING_CONTEXT' ? 'waiting_context' : 'failed',
                                    session_id: derived.sessionId, task_id: params.task_id, checkpoint };
                                return;
                            }
                            if (candidate.state === 'WAITING_CONTEXT') authorityStore.recordRevisionPhase({
                                taskId: params.task_id, revisionId: params.revision_id, from: 'WAITING_CONTEXT', to: 'EXECUTING',
                                candidateSha256: candidate.candidate_sha256 || candidate.source_fingerprint });
                        }
                        const dispatchStore = params.revision_id
                            ? authorityStore.forRevision(params.task_id, params.revision_id) : authorityStore;
                        if (params.revision_id) {
                            const scoped = dispatchStore.derive();
                            const candidate = scoped.tasks[params.task_id];
                            enrichedTasks[params.task_id] = candidate;
                            Object.assign(enrichedDerived, scoped, { tasks: enrichedTasks });
                        }
                        const claimed = [], parked = [];
                        for (const [taskId, task] of Object.entries(enrichedTasks)) {
                            if (!task.waitingContext || task.isolatedHandoff || task.state === 'TASK_VERIFIED') continue;
                            const now = dispatchStore.derive();
                            const checkpoint = continuationCheckpoint(now, taskId);
                            if (checkpoint.status !== 'EVALUATE_CONTEXT') continue;
                            if (now.tasks[taskId].contextDispatch?.status === 'claimed'
                                || (!contextUndelivered(now.tasks[taskId])
                                    && JSON.stringify(now.tasks[taskId].contextDispatch?.reply_ids) === JSON.stringify(checkpoint.reply_ids))) {
                                parked.push({ taskId, status: now.tasks[taskId].contextDispatch?.status === 'waiting_context'
                                    ? 'NEEDS_CONTEXT' : 'RECONCILIATION_REQUIRED' });
                                delete enrichedTasks[taskId];
                                continue;
                            }
                            const executionId = crypto.randomUUID();
                            dispatchStore.append({ schema_version: 2, type: 'task.context.dispatch.claimed', task_id: taskId,
                                execution_id: executionId, controller_pid: process.pid,
                                attempt: task.isolatedWorkspace?.attempt || task.correction?.attempt || 1,
                                reply_ids: checkpoint.reply_ids });
                            claimed.push({ taskId, executionId });
                        }
                        workerStart.state = 'running';
                        let results;
                        try {
                            results = Object.keys(enrichedTasks).length
                                ? await effectiveOrchestrator.runTask(enrichedDerived, { resume: true, signal: shutdownController.signal,
                                    ...(params.revision_id ? { revision_id: params.revision_id, task_id: params.task_id } : {}) }) : [];
                            results = [...(results || []), ...parked];
                        } finally {
                            for (const { taskId, executionId } of claimed) {
                                dispatchStore.append({ schema_version: 2, type: 'task.context.dispatch.settled', task_id: taskId,
                                    execution_id: executionId, status: results ? dispatchState(results) : 'failed' });
                            }
                        }
                        if (params.revision_id && results?.some((result) => result.status === 'NEEDS_CONTEXT')) {
                            const candidate = authorityStore.derive().tasks[params.task_id]?.active_revision;
                            if (candidate?.state === 'EXECUTING') authorityStore.recordRevisionPhase({
                                taskId: params.task_id, revisionId: params.revision_id, from: 'EXECUTING', to: 'WAITING_CONTEXT',
                                candidateSha256: candidate.source_fingerprint });
                        }
                        // Results describe this dispatch, not terminal session authority.
                        const notStarted = Array.isArray(results)
                            ? (results.length === 0 ? { reason: 'No eligible worker task' }
                                : results.find(result => result?.skipped || result?.status === 'INCOMPLETE')) : null;
                        workerStart = { ...workerStart, state: dispatchState(results),
                            ...(notStarted ? { error: { code: 'WORKER_NOT_STARTED',
                                message: redactDiagnostic(notStarted.reason || notStarted.status) } } : {}) };
                    } catch (err) {
                        workerStart = { ...workerStart, state: 'failed', error: {
                            code: err.code || 'DUAL_WORKER_FAILED',
                            message: redactDiagnostic(err.message || String(err)),
                        } };
                        logDaemonDiagnostic('workerStart.failed', { task_id: params.task_id,
                            revision_id: params.revision_id, ...workerStart.error });
                    } finally {
                        isWorkerRunning = false;
                        resolveWorkerDrain();
                        if (!isStopped) {
                            scheduleContextReconciliation();
                            runPendingReviews().catch(() => {});
                        }
                    }
                });
                // Wait only for the startup callback and its immediate rejections,
                // never for the provider pipeline. Later failures remain visible in status.
                await new Promise(resolve => setImmediate(resolve));
            }
        }

    }

    async function handleSessionResume(params, res) {
        let derived;
        try {
            derived = authorityStore.derive();
        } catch (err) {
            return sendError(res, 500, 'DUAL_INTEGRITY_CORRUPT', `Failed to read authority store: ${err.message}`);
        }

        if (!derived.sessionId) {
            return sendError(res, 400, 'DUAL_SESSION_NOT_FOUND', 'No session initialized');
        }

        if (derived.sessionState === 'BLOCKED') {
            return sendError(res, 400, 'DUAL_SESSION_BLOCKED', 'Cannot resume BLOCKED session');
        }

        if (params.task_id !== undefined && (typeof params.task_id !== 'string' || !Object.hasOwn(derived.tasks, params.task_id))) {
            return sendError(res, 400, 'DUAL_TASK_NOT_FOUND', 'Requested authority task does not exist');
        }
        if (params.plan_revision !== undefined && params.plan_revision !== derived.planRevision) {
            return sendError(res, 409, 'DUAL_PLAN_REVISION_MISMATCH', 'Plan revision changed before continuation');
        }

        if (params.revision_id) {
            try {
                const candidate = authorityStore.forRevision(params.task_id, params.revision_id).derive();
                assertRuntimeCoverage(canonicalWorkspaceRoot, { derived: candidate });
            } catch (error) { return sendError(res, 409, error.code || 'DUAL_REVISION_INVALID', error.message); }
        }
        if (derived.plan && !params.revision_id) {
            try {
                let gate = inspectRuntimeCoverage(canonicalWorkspaceRoot, { derived });
                if (gate.state === 'DRAFT' && effectiveOrchestrator?.prepareCoverage) {
                    gate = await effectiveOrchestrator.prepareCoverage(derived);
                }
                if (!['PASSED', 'LEGACY_UNCHECKED'].includes(gate.state)) {
                    return sendResult(res, 200, { session_id: derived.sessionId, state: derived.sessionState,
                        resumed: false, ok: false, code: 'SPEC_COVERAGE_REQUIRED', coverage: gate,
                        artifact_path: gate.artifact_path, report_path: gate.report_path, pending_ids: gate.pending_ids || [] });
                }
            } catch (error) {
                return sendError(res, 409, error.code || 'SPEC_COVERAGE_REQUIRED', error.message, error.details || {});
            }
        }
        await dispatchWorker(derived, params);

        const resumed = workerStart?.session_id === derived.sessionId
            && ['running', 'completed', 'waiting_context', 'verified'].includes(workerStart.state);
        // Controllers that observe authority separately only need the dispatch acknowledgement.
        if (params.projection === 'ack') {
            return sendResult(res, 200, {
                session_id: derived.sessionId,
                state: derived.sessionState,
                session_state: derived.sessionState,
                plan_revision: derived.planRevision,
                resumed,
                worker_running: isWorkerRunning,
            });
        }

        return sendResult(res, 200, {
            session_id: derived.sessionId,
            state: derived.sessionState,
            session_state: derived.sessionState,
            plan_revision: derived.planRevision,
            current_baseline: derived.currentBaseline,
            tasks: derived.tasks,
            leases: derived.leases,
            gates: derived.gates,
            resumed,
            worker_running: isWorkerRunning,
            worker_start: workerStart,
        });
    }

    function handleHookEvaluate(params, res) {
        const hookEvent = params.hook_event_name || params.event_name || params.hookEventName;
        if (typeof params.tool_name === 'string' && params.tool_name.startsWith('mcp__stitch__') && params.operation !== 'external') {
            return sendResult(res, 200, { decision: 'deny', permissionDecision: 'deny', reason: 'Stitch tool requires exact external authorization' });
        }
        if (params.operation === 'external') {
            const deny = (reason) => sendResult(res, 200, { decision: 'deny', permissionDecision: 'deny', reason, permissionDecisionReason: reason });
            try {
                if (!['PreToolUse', 'PostToolUse'].includes(hookEvent) || params.owner !== 'codex') return deny('Invalid external operation owner/event');
                const current = authorityStore.derive();
                if (current.sessionState !== 'EXECUTING') return deny('External operation requires executing session');
                const matches = Object.values(current.tasks).map((task) => ({ task,
                    match: exactExternalOperation(task, params.tool_name, params.tool_input) })).filter((value) => value.match);
                if (matches.length !== 1) return deny('External operation lacks a unique exact registered grant');
                const { task, match } = matches[0];
                if (params.task_id !== task.task_id) return deny('External task mismatch');
                if (Object.values(current.leases || {}).some((lease) => ['active', 'expired'].includes(lease.status) && lease.owner === 'agy')) {
                    return deny('External operation waits for active AGY lease release');
                }
                validateTaskPath(canonicalWorkspaceRoot, match.grant.evidence_file);
                const prior = task.externalReservations?.[match.fingerprint];
                if (hookEvent === 'PreToolUse') {
                    if (prior) return deny('External operation already reserved; inspect remote state before any new authorized action');
                    authorityStore.append({ schema_version: 2, type: 'task.external.reserved', task_id: task.task_id, fingerprint: match.fingerprint });
                } else {
                    if (!prior) return deny('External operation has no durable reservation');
                    if (!prior.observed) authorityStore.append({ schema_version: 2, type: 'task.external.observed', task_id: task.task_id, fingerprint: match.fingerprint });
                }
                return sendResult(res, 200, { decision: 'allow', permissionDecision: 'allow' });
            } catch { return deny('External operation authority validation failed'); }
        }

        // 1. Non-mutating events are allowed
        if (
            hookEvent === 'SessionStart' ||
            hookEvent === 'UserPromptSubmit' ||
            hookEvent === 'PostToolUse'
        ) {
            return sendResult(res, 200, {
                decision: 'allow',
                permissionDecision: 'allow',
            });
        }

        const operation = params.operation;

        // 2. Strict normalized operation enum check
        if (operation === 'read') {
            // Only strict read operation may bypass task/lease/file scope
            return sendResult(res, 200, {
                decision: 'allow',
                permissionDecision: 'allow',
            });
        }

        if (operation !== 'write' && operation !== 'execute') {
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: `[omni-blocked] unknown or unsupported operation: ${operation || 'unspecified'}`,
                permissionDecisionReason: `[omni-blocked] unknown or unsupported operation: ${operation || 'unspecified'}`,
            });
        }

        let derived;
        try {
            derived = authorityStore.derive();
        } catch (err) {
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: `[omni-blocked] authority store error: ${err.message}`,
                permissionDecisionReason: `[omni-blocked] authority store error: ${err.message}`,
            });
        }

        if (derived.sessionState === 'BLOCKED') {
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: '[omni-blocked] session is BLOCKED',
                permissionDecisionReason: '[omni-blocked] session is BLOCKED',
            });
        }

        const taskId = params.task_id || params.taskId;
        if (!taskId) {
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: '[omni-blocked] mutating tool requires a valid task_id',
                permissionDecisionReason: '[omni-blocked] mutating tool requires a valid task_id',
            });
        }

        const task = derived.tasks ? derived.tasks[taskId] : null;
        if (!task) {
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: `[omni-blocked] task ${taskId} not found in plan`,
                permissionDecisionReason: `[omni-blocked] task ${taskId} not found in plan`,
            });
        }

        const activeCorrection = derived.activeAcceptanceCorrection;
        const hasAcceptanceCorrectionAuthority = Boolean(
            activeCorrection &&
            activeCorrection.legacy !== true &&
            activeCorrection.taskId === taskId &&
            derived.sessionState === 'ACCEPTANCE' &&
            params.owner === 'codex'
        );

        if (derived.sessionState === 'ACCEPTANCE' && !hasAcceptanceCorrectionAuthority) {
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: '[omni-blocked] mutations in ACCEPTANCE phase require an active authorized acceptance correction',
                permissionDecisionReason: '[omni-blocked] mutations in ACCEPTANCE phase require an active authorized acceptance correction',
            });
        }

        if (derived.sessionState === 'VERIFIED') {
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: '[omni-blocked] session is already VERIFIED, mutations are not permitted',
                permissionDecisionReason: '[omni-blocked] session is already VERIFIED, mutations are not permitted',
            });
        }

        if (!hasAcceptanceCorrectionAuthority && task.state === 'REGISTERED') {
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: `[omni-blocked] task ${taskId} is not routed`,
                permissionDecisionReason: `[omni-blocked] task ${taskId} is not routed`,
            });
        }

        const requestedOwner = params.owner;
        if (!hasAcceptanceCorrectionAuthority && requestedOwner && requestedOwner !== task.owner) {
            const ownerMsg = task.owner === 'agy' ? 'AGY_OWNED' : 'CODEX_OWNED';
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: `[omni-blocked] task is ${ownerMsg}, owner mismatch: ${requestedOwner}`,
                permissionDecisionReason: `[omni-blocked] task is ${ownerMsg}, owner mismatch: ${requestedOwner}`,
            });
        }

        // Check active lease
        let hasActiveLease = false;
        for (const lease of Object.values(derived.leases || {})) {
            if (lease.task_id === taskId && lease.status === 'active') {
                if (!requestedOwner || lease.owner === requestedOwner) {
                    hasActiveLease = true;
                    break;
                }
            }
        }

        const hasInteractiveCodexAuthority = (
            !hasActiveLease &&
            requestedOwner === 'codex' &&
            task.owner === 'codex' &&
            task.state === 'ROUTED'
        );

        if (!hasActiveLease && !hasInteractiveCodexAuthority && !hasAcceptanceCorrectionAuthority) {
            return sendResult(res, 200, {
                decision: 'deny',
                permissionDecision: 'deny',
                reason: `[omni-blocked] no active lease for task ${taskId}`,
                permissionDecisionReason: `[omni-blocked] no active lease for task ${taskId}`,
            });
        }

        const allowed = (
            hasAcceptanceCorrectionAuthority
                ? (activeCorrection.allowed_files || activeCorrection.allowedFiles || [])
                : (task.allowed_files || task.allowedFiles || [])
        ).map((f) => f.replace(/\\/g, '/'));

        if (operation === 'write') {
            const filePath =
                params.file_path ||
                params.filePath ||
                (params.tool_input && (params.tool_input.path || params.tool_input.file_path || params.tool_input.file)) ||
                (params.tool_args && (params.tool_args.path || params.tool_args.file_path || params.tool_args.file));

            if (!filePath || typeof filePath !== 'string' || filePath.trim().length === 0) {
                return sendResult(res, 200, {
                    decision: 'deny',
                    permissionDecision: 'deny',
                    reason: '[omni-blocked] write operation requires a valid file_path',
                    permissionDecisionReason: '[omni-blocked] write operation requires a valid file_path',
                });
            }

            let normPath;
            try {
                normPath = normalizeRepoPath(canonicalWorkspaceRoot, filePath);
            } catch (err) {
                return sendResult(res, 200, {
                    decision: 'deny',
                    permissionDecision: 'deny',
                    reason: `[omni-blocked] invalid file path: ${err.message}`,
                    permissionDecisionReason: `[omni-blocked] invalid file path: ${err.message}`,
                });
            }

            if (!allowed.includes(normPath)) {
                return sendResult(res, 200, {
                    decision: 'deny',
                    permissionDecision: 'deny',
                    reason: `[omni-blocked] file outside allowed scope: ${filePath}`,
                    permissionDecisionReason: `[omni-blocked] file outside allowed scope: ${filePath}`,
                });
            }

            return sendResult(res, 200, {
                decision: 'allow',
                permissionDecision: 'allow',
            });
        }

        if (operation === 'execute') {
            const declaredPaths = params.declared_paths || params.declaredPaths;
            if (!Array.isArray(declaredPaths) || declaredPaths.length === 0) {
                return sendResult(res, 200, {
                    decision: 'deny',
                    permissionDecision: 'deny',
                    reason: '[omni-blocked] execute operation requires non-empty declared_paths',
                    permissionDecisionReason: '[omni-blocked] execute operation requires non-empty declared_paths',
                });
            }

            for (const p of declaredPaths) {
                if (!p || typeof p !== 'string' || p.trim().length === 0) {
                    return sendResult(res, 200, {
                        decision: 'deny',
                        permissionDecision: 'deny',
                        reason: '[omni-blocked] declared path must be a non-empty string',
                        permissionDecisionReason: '[omni-blocked] declared path must be a non-empty string',
                    });
                }
                let normP;
                try {
                    normP = normalizeRepoPath(canonicalWorkspaceRoot, p);
                } catch (err) {
                    return sendResult(res, 200, {
                        decision: 'deny',
                        permissionDecision: 'deny',
                        reason: `[omni-blocked] invalid declared path: ${err.message}`,
                        permissionDecisionReason: `[omni-blocked] invalid declared path: ${err.message}`,
                    });
                }
                if (!allowed.includes(normP)) {
                    return sendResult(res, 200, {
                        decision: 'deny',
                        permissionDecision: 'deny',
                        reason: `[omni-blocked] declared path outside allowed scope: ${p}`,
                        permissionDecisionReason: `[omni-blocked] declared path outside allowed scope: ${p}`,
                    });
                }
            }

            return sendResult(res, 200, {
                decision: 'allow',
                permissionDecision: 'allow',
            });
        }

        return sendResult(res, 200, {
            decision: 'deny',
            permissionDecision: 'deny',
            reason: '[omni-blocked] operation is unknown or denied',
            permissionDecisionReason: '[omni-blocked] operation is unknown or denied',
        });
    }

    async function handleCompletionEvaluate(params, res) {
        let derived;
        try {
            derived = authorityStore.derive();
        } catch (err) {
            return sendResult(res, 200, {
                verified: false,
                session_state: 'UNKNOWN',
                blockers: [`AUTHORITY_STORE_CORRUPT: ${err.message}`],
            });
        }

        let coverageError;
        if (derived.plan) {
            try { assertRuntimeCoverage(canonicalWorkspaceRoot, { derived }); }
            catch (error) { coverageError = error; }
        }

        // 1. Process optional qc_evidence from Codex
        if (!coverageError && params.qc_evidence && typeof params.qc_evidence === 'object') {
            let qc;
            try {
                qc = parseContract(QcEvidenceSchema, params.qc_evidence, 'qc_evidence');
            } catch (err) {
                return sendError(res, 400, 'DUAL_QC_INVALID_SCHEMA', `qc_evidence schema validation failed: ${err.message}`);
            }

            const taskId = qc.task_id;
            let task = derived.tasks ? derived.tasks[taskId] : null;
            if (!task) {
                return sendError(res, 400, 'DUAL_TASK_NOT_FOUND', `Task not registered: ${taskId}`);
            }

            const allEvents = authorityStore.readEvents();
            const planReg = allEvents.find(e => e.type === 'plan.registered');
            if (planReg && Array.isArray(planReg.tasks)) {
                const regTask = planReg.tasks.find(pt => pt.task_id === taskId);
                if (regTask) {
                    task = { ...regTask, ...task };
                }
            }

            const expectedWorkerModel = resolveConfiguredWorkerModel(canonicalWorkspaceRoot, { ...options, worker: task.worker, workerModel: task.model || options.workerModel });
            const expectedWorkerEffort = resolveConfiguredWorkerEffort(canonicalWorkspaceRoot, { ...options, worker: task.worker, workerEffort: task.effort || options.workerEffort });
            if (task.owner === 'agy') {
                const configError = workerConfigurationError(expectedWorkerModel, expectedWorkerEffort,
                    resolveConfiguredWorkerRuntime(canonicalWorkspaceRoot, { ...options, worker: task.worker }));
                if (configError) return sendError(res, 400, 'DUAL_WORKER_CONFIG_MISSING', configError);
            }

            if (qc.plan_revision !== derived.planRevision) {
                return sendError(res, 400, 'DUAL_PLAN_REVISION_MISMATCH', `qc_evidence plan revision (${qc.plan_revision}) does not match session plan revision (${derived.planRevision})`);
            }

            if (!Array.isArray(qc.findings) || qc.findings.length > 0) {
                return sendError(res, 400, 'DUAL_QC_FINDINGS_NONEMPTY', `qc_evidence findings must be an empty array for SUCCESS verdict`);
            }

            if (!Array.isArray(qc.command_outputs) || qc.command_outputs.length === 0) {
                return sendError(res, 400, 'DUAL_QC_COMMANDS_EMPTY', `qc_evidence command_outputs must not be empty`);
            }

            for (const cmd of qc.command_outputs) {
                if (typeof cmd.exit_code !== 'number' || !Number.isSafeInteger(cmd.exit_code) || cmd.exit_code !== 0) {
                    return sendError(res, 400, 'DUAL_QC_COMMAND_FAILED', `qc_evidence command '${cmd.command}' failed with exit code ${cmd.exit_code}`);
                }
            }

            if (!derived.currentBaseline || !derived.currentBaseline.id) {
                return sendError(res, 400, 'DUAL_BASELINE_INVALID', 'Task QC requires an initialized baseline in session');
            }

            let diffInfo;
            if (derived.currentBaseline.kind === 'snapshot') {
                const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
                let initialSnapshot;
                try {
                    initialSnapshot = readInitialSnapshot({
                        authorityDir,
                        sessionId: derived.sessionId,
                        workspaceId: derived.workspaceId,
                        workspaceRoot: canonicalWorkspaceRoot,
                        fsImpl,
                        cryptoImpl,
                    });
                } catch (err) {
                    return sendError(res, 400, 'DUAL_SNAPSHOT_CORRUPT', `Failed to read initial snapshot: ${err.message}`);
                }
                const { baseline: snapBaseline, excludedPaths } = configuredSnapshotBaseline();
                diffInfo = snapBaseline.fingerprint(initialSnapshot.identity, initialSnapshot.manifest, { excludedPaths });
            } else if (derived.currentBaseline.kind === 'git') {
                try {
                    diffInfo = captureDiffFingerprint({
                        repoRoot: canonicalWorkspaceRoot,
                        baseCommit: derived.currentBaseline.id,
                        excludedPaths: ['.omni'],
                    });
                } catch (err) {
                    return sendError(res, 400, 'DUAL_DIFF_FAILED', `Failed to measure workspace diff: ${err.message}`);
                }
            } else {
                return sendError(res, 400, 'DUAL_BASELINE_INVALID', `Unsupported baseline kind: ${derived.currentBaseline.kind}`);
            }

            if (qc.diff_fingerprint !== diffInfo.patchSha256) {
                return sendError(res, 400, 'DUAL_FINGERPRINT_MISMATCH', `qc_evidence diff fingerprint (${qc.diff_fingerprint}) does not match workspace diff (${diffInfo.patchSha256})`);
            }

            const measuredFilesSorted = [...diffInfo.files].sort();
            const qcFilesSorted = [...qc.modified_files].sort();
            if (measuredFilesSorted.length !== qcFilesSorted.length || !measuredFilesSorted.every((f, i) => f === qcFilesSorted[i])) {
                return sendError(res, 400, 'DUAL_MODIFIED_FILES_MISMATCH', `qc_evidence modified_files do not match measured workspace files`);
            }

            if (measuredFilesSorted.length === 0) {
                const allowEmpty = task.allow_no_op === true || (Array.isArray(task.risk_flags) && task.risk_flags.includes('allow_no_op'));
                if (!allowEmpty) {
                    return sendError(res, 400, 'DUAL_EMPTY_DIFF_BLOCKED', `Task ${taskId} produced no modified files and no-op is not declared allowed`);
                }
            }

            // Artifact correlation for AGY task
            const taskRunDir = path.join(canonicalWorkspaceRoot, '.omni', 'codex-gemini', 'runs', taskId);
            try {
                assertRuntimeCoverageReview(canonicalWorkspaceRoot, taskRunDir, taskId, { derived });
            } catch (error) { return sendError(res, 409, error.code || 'SPEC_COVERAGE_REQUIRED', error.message, error.details || {}); }

            const contextPath = path.join(taskRunDir, 'context.json');
            const specPath = path.join(taskRunDir, 'spec.json');
            const routePath = path.join(taskRunDir, 'route.json');
            const evidencePath = path.join(taskRunDir, 'evidence.json');
            const reviewPath = path.join(taskRunDir, 'review.json');
            const eventsPath = path.join(taskRunDir, 'events.ndjson');

            if (task.owner === 'agy') {
                if (
                    !fsImpl.existsSync(contextPath) ||
                    !fsImpl.existsSync(specPath) ||
                    !fsImpl.existsSync(routePath) ||
                    !fsImpl.existsSync(evidencePath) ||
                    !fsImpl.existsSync(reviewPath) ||
                    !fsImpl.existsSync(eventsPath)
                ) {
                    return sendError(res, 400, 'DUAL_ARTIFACT_MISSING', `AGY execution artifacts missing for task ${taskId}`);
                }

                let contextObj, specObj, routeObj, evidenceObj, reviewObj, eventLines;
                try {
                    contextObj = parseContract(ContextSchema, JSON.parse(fsImpl.readFileSync(contextPath, 'utf8')), 'context');
                    specObj = parseContract(SpecSchema, JSON.parse(fsImpl.readFileSync(specPath, 'utf8')), 'spec');
                    routeObj = parseContract(RouteSchema, JSON.parse(fsImpl.readFileSync(routePath, 'utf8')), 'route');
                    evidenceObj = parseContract(EvidenceSchema, JSON.parse(fsImpl.readFileSync(evidencePath, 'utf8')), 'evidence');
                    reviewObj = parseContract(ReviewSchema, JSON.parse(fsImpl.readFileSync(reviewPath, 'utf8')), 'review');

                    eventLines = fsImpl.readFileSync(eventsPath, 'utf8').trim().split('\n').filter(Boolean);
                    if (eventLines.length === 0) {
                        throw new Error('events.ndjson is empty');
                    }
                    for (const line of eventLines) {
                        parseContract(EventSchema, JSON.parse(line), 'event log line');
                    }
                } catch (err) {
                    return sendError(res, 400, 'DUAL_ARTIFACT_CORRUPT', `Artifact validation failed for task ${taskId}: ${err.message}`);
                }

                if (
                    contextObj.task_id !== taskId ||
                    specObj.task_id !== taskId ||
                    routeObj.task_id !== taskId ||
                    evidenceObj.task_id !== taskId ||
                    reviewObj.task_id !== taskId
                ) {
                    return sendError(res, 400, 'DUAL_CORRELATION_ERROR', `task_id mismatch across artifacts for task ${taskId}`);
                }

                let contextBase, specBase, routeBase, evidenceBase, reviewBase;
                try {
                    contextBase = normalizeBaselineCorrelation(contextObj, 'context');
                    specBase = normalizeBaselineCorrelation(specObj, 'spec');
                    routeBase = normalizeBaselineCorrelation(routeObj, 'route');
                    evidenceBase = normalizeBaselineCorrelation(evidenceObj, 'evidence');
                    reviewBase = normalizeBaselineCorrelation(reviewObj, 'review');
                } catch (err) {
                    return sendError(res, 400, 'DUAL_BASELINE_MISMATCH', `Artifact baseline normalization failed: ${err.message}`);
                }

                if (
                    contextBase.id !== derived.currentBaseline.id || contextBase.kind !== derived.currentBaseline.kind ||
                    specBase.id !== derived.currentBaseline.id || specBase.kind !== derived.currentBaseline.kind ||
                    routeBase.id !== derived.currentBaseline.id || routeBase.kind !== derived.currentBaseline.kind ||
                    evidenceBase.id !== derived.currentBaseline.id || evidenceBase.kind !== derived.currentBaseline.kind ||
                    reviewBase.id !== derived.currentBaseline.id || reviewBase.kind !== derived.currentBaseline.kind
                ) {
                    return sendError(res, 400, 'DUAL_BASELINE_MISMATCH', `baseline mismatch in artifacts for task ${taskId}`);
                }

                const taskAllowed = task.allowed_files || task.allowedFiles || [];
                const expectedGoal = task.goal || task.title;
                if (specObj.goal !== expectedGoal) {
                    return sendError(res, 400, 'DUAL_CORRELATION_ERROR', `spec.json goal mismatch for task ${taskId}`);
                }
                if (
                    JSON.stringify(specObj.allowed_files) !== JSON.stringify(taskAllowed)
                ) {
                    return sendError(res, 400, 'DUAL_CORRELATION_ERROR', `spec.json allowed_files mismatch for task ${taskId}`);
                }
                if (
                    JSON.stringify(specObj.deny_patterns) !== JSON.stringify(task.deny_patterns || task.denyPatterns || [])
                ) {
                    return sendError(res, 400, 'DUAL_CORRELATION_ERROR', `spec.json deny_patterns mismatch for task ${taskId}`);
                }
                if (JSON.stringify(specObj.context_files || []) !== JSON.stringify(task.context_files || [])) {
                    return sendError(res, 400, 'DUAL_CORRELATION_ERROR', `spec.json context_files mismatch for task ${taskId}`);
                }
                const expectedCmds = task.validation_commands || task.validationCommands || [];
                if (specObj.validation_commands.length !== expectedCmds.length) {
                    return sendError(res, 400, 'DUAL_CORRELATION_ERROR', `spec.json validation_commands length mismatch for task ${taskId}`);
                }
                for (let i = 0; i < expectedCmds.length; i++) {
                    const sc = specObj.validation_commands[i];
                    const tc = expectedCmds[i];
                    if (sc.program !== tc.program || JSON.stringify(sc.args) !== JSON.stringify(tc.args) || sc.cwd !== tc.cwd) {
                        return sendError(res, 400, 'DUAL_CORRELATION_ERROR', `spec.json validation_commands mismatch at index ${i} for task ${taskId}`);
                    }
                }
                if (JSON.stringify(specObj.risk_flags) !== JSON.stringify([])) {
                    return sendError(res, 400, 'DUAL_CORRELATION_ERROR', `spec.json risk_flags mismatch for task ${taskId}`);
                }
                if (specObj.permission_authority !== 'dual-init-dangerous-auto-v1') {
                    return sendError(res, 400, 'DUAL_CORRELATION_ERROR', `spec.json permission_authority mismatch for task ${taskId}`);
                }

                if (
                    JSON.stringify(routeObj.allowed_files) !== JSON.stringify(taskAllowed)
                ) {
                    return sendError(res, 400, 'DUAL_ROUTE_MISMATCH', `route.json allowed_files mismatch for task ${taskId}`);
                }

                if (routeObj.owner !== 'gemini' || routeObj.model !== expectedWorkerModel || routeObj.effort !== expectedWorkerEffort) {
                    return sendError(res, 400, 'DUAL_ROUTE_MISMATCH', `route.json has invalid owner/model/effort for task ${taskId}`);
                }
                if (evidenceObj.status !== 'SUCCESS') {
                    return sendError(res, 400, 'DUAL_EVIDENCE_NOT_SUCCESS', `evidence.json status is not SUCCESS for task ${taskId}`);
                }
                if (!Array.isArray(evidenceObj.command_outputs) || evidenceObj.command_outputs.length === 0) {
                    return sendError(res, 400, 'DUAL_EVIDENCE_NOT_SUCCESS', `evidence.json command_outputs must be non-empty for task ${taskId}`);
                }
                for (const cmd of evidenceObj.command_outputs) {
                    if (typeof cmd.exit_code !== 'number' || cmd.exit_code !== 0) {
                        return sendError(res, 400, 'DUAL_VALIDATION_COMMAND_FAILED', `Validation command '${cmd.command}' in evidence.json failed with exit code ${cmd.exit_code}`);
                    }
                }
                const evModifiedSorted = [...evidenceObj.modified_files].sort();
                if (evModifiedSorted.length !== measuredFilesSorted.length || !evModifiedSorted.every((f, i) => f === measuredFilesSorted[i])) {
                    return sendError(res, 400, 'DUAL_EVIDENCE_FILES_MISMATCH', `evidence.json modified_files do not match measured workspace files`);
                }
                if (reviewObj.recommendation !== 'APPROVE') {
                    return sendError(res, 400, 'DUAL_REVIEW_NOT_APPROVED', `review.json recommendation is ${reviewObj.recommendation}, not APPROVE`);
                }

                const parsedEvents = [];
                for (const line of eventLines) {
                    parsedEvents.push(parseContract(EventSchema, JSON.parse(line), 'event log line'));
                }
                try {
                    validateEventSequence(parsedEvents, taskId, derived.currentBaseline);
                    validatePhaseArtifactHashes(taskRunDir, parsedEvents);
                } catch (err) {
                    return sendError(res, 400, 'DUAL_EVENT_SEQUENCE_INVALID', `Event log validation failed for task ${taskId}: ${err.message}`);
                }
            }

            if (task.state === 'TASK_VERIFIED') {
                if (
                    task.diff_fingerprint !== diffInfo.patchSha256 ||
                    task.verdict !== 'SUCCESS' ||
                    (task.verified_by !== 'codex' && task.verifiedBy !== 'codex')
                ) {
                    return sendError(res, 400, 'DUAL_QC_CONFLICT', `Task ${taskId} is already verified with conflicting evidence`);
                }
            } else {
                let qcLease;
                try {
                    qcLease = authorityStore.acquireLease(taskId, 'codex', { ttl_ms: 60_000 });
                } catch (err) {
                    return sendError(res, 500, 'DUAL_LEASE_FAILED', `Failed to acquire QC lease on task ${taskId}: ${err.message}`);
                }

                try {
                    if (task.owner === 'agy') {
                        const contextSha = cryptoImpl.createHash('sha256').update(fsImpl.readFileSync(contextPath)).digest('hex');
                        const evidenceSha = cryptoImpl.createHash('sha256').update(fsImpl.readFileSync(evidencePath)).digest('hex');
                        const reviewSha = cryptoImpl.createHash('sha256').update(fsImpl.readFileSync(reviewPath)).digest('hex');

                        if (!derived.gates || !derived.gates[`delegation-${taskId}`] || derived.gates[`delegation-${taskId}`].status !== 'PASSED') {
                            const ack1 = authorityStore.append({
                                schema_version: 2,
                                type: 'gate.result',
                                gate_id: `delegation-${taskId}`,
                                task_id: taskId,
                                status: 'PASSED',
                                reason: `Delegation scout and spec validated for task ${taskId}`,
                                details: {
                                    required: true,
                                    task_id: taskId,
                                    worker: 'agy',
                                    model: expectedWorkerModel,
                                    effort: expectedWorkerEffort,
                                },
                                evidence_sha256: contextSha,
                            });
                            if (!ack1 || ack1.type !== 'gate.result') throw new Error(`Failed to append delegation gate for ${taskId}`);
                        }

                        if (!derived.gates || !derived.gates[`scope-${taskId}`] || derived.gates[`scope-${taskId}`].status !== 'PASSED') {
                            const ack2 = authorityStore.append({
                                schema_version: 2,
                                type: 'gate.result',
                                gate_id: `scope-${taskId}`,
                                task_id: taskId,
                                status: 'PASSED',
                                reason: `Scope and diff validated for task ${taskId}`,
                                details: {
                                    required: true,
                                    task_id: taskId,
                                    modified_files: diffInfo.files,
                                    diff_fingerprint: diffInfo.patchSha256,
                                },
                                evidence_sha256: evidenceSha,
                            });
                            if (!ack2 || ack2.type !== 'gate.result') throw new Error(`Failed to append scope gate for ${taskId}`);
                        }

                        if (!derived.gates || !derived.gates[`review-${taskId}`] || derived.gates[`review-${taskId}`].status !== 'PASSED') {
                            const ack3 = authorityStore.append({
                                schema_version: 2,
                                type: 'gate.result',
                                gate_id: `review-${taskId}`,
                                task_id: taskId,
                                status: 'PASSED',
                                reason: `Review approval validated for task ${taskId}`,
                                details: {
                                    required: true,
                                    task_id: taskId,
                                    recommendation: 'APPROVE',
                                    diff_fingerprint: diffInfo.patchSha256,
                                },
                                evidence_sha256: reviewSha,
                            });
                            if (!ack3 || ack3.type !== 'gate.result') throw new Error(`Failed to append review gate for ${taskId}`);
                        }
                    }

                    const compAck = authorityStore.append({
                        schema_version: 2,
                        type: 'task.completed',
                        task_id: taskId,
                        owner: task.owner,
                        authority_state: 'TASK_VERIFIED',
                        modified_files: diffInfo.files,
                        diff_fingerprint: diffInfo.patchSha256,
                        verdict: 'SUCCESS',
                        verified_by: 'codex',
                    });
                    if (!compAck || compAck.type !== 'task.completed') throw new Error(`Failed to append task.completed for ${taskId}`);

                    authorityStore.releaseLease(qcLease.lease_id, taskId, 'codex', { reason: 'codex_qc_verified' });
                } catch (err) {
                    let releaseErr = null;
                    try {
                        authorityStore.releaseLease(qcLease.lease_id, taskId, 'codex', { reason: `qc_error: ${err.message}` });
                    } catch (rErr) {
                        releaseErr = rErr;
                    }
                    if (releaseErr) {
                        return sendError(res, 500, 'DUAL_QC_FAILED', `Failed to record task completion for ${taskId}: ${err.message}; lease release also failed: ${releaseErr.message}`);
                    }
                    return sendError(res, 500, 'DUAL_QC_FAILED', `Failed to record task completion for ${taskId}: ${err.message}`);
                }

                derived = authorityStore.derive();
            }
        }

        // 2. Process optional quality_evidence
        if (!coverageError && params.quality_evidence && typeof params.quality_evidence === 'object') {
            let qe;
            try {
                qe = parseContract(QualityEvidenceSchema, params.quality_evidence, 'quality_evidence');
            } catch (err) {
                return sendError(res, 400, 'DUAL_QUALITY_INVALID_SCHEMA', `quality_evidence schema validation failed: ${err.message}`);
            }

            try {
                let currentQualityFingerprint;
                if (derived.currentBaseline && derived.currentBaseline.kind === 'snapshot') {
                    const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
                    const initialSnapshot = readInitialSnapshot({
                        authorityDir,
                        sessionId: derived.sessionId,
                        workspaceId: derived.workspaceId,
                        workspaceRoot: canonicalWorkspaceRoot,
                        fsImpl,
                        cryptoImpl,
                    });
                    const { baseline: snapBaseline, excludedPaths } = configuredSnapshotBaseline();
                    currentQualityFingerprint = snapBaseline.fingerprint(
                        initialSnapshot.identity,
                        initialSnapshot.manifest,
                        { excludedPaths }
                    ).patchSha256;
                } else {
                    currentQualityFingerprint = captureDiffFingerprint({
                        repoRoot: canonicalWorkspaceRoot,
                        baseCommit: derived.currentBaseline ? derived.currentBaseline.id : undefined,
                        excludedPaths: ['.omni'],
                    }).patchSha256;
                }
                if (!digestEqual(qe.diff_fingerprint, currentQualityFingerprint)) {
                    return sendError(res, 400, 'DUAL_QUALITY_ERROR', `Diff fingerprint mismatch: fresh diff is ${currentQualityFingerprint}, input got ${qe.diff_fingerprint}`);
                }
                const persistedUi = persistedUiRequirement(derived);
                if (!persistedUi.policySha256) {
                    return sendError(res, 400, 'DUAL_QUALITY_ARTIFACT_BINDING', 'Legacy session has no persisted acceptance policy; create a new run before submitting fresh quality evidence');
                }
                try {
                    if (!trustedQualityRunner) {
                        return sendError(res, 400, 'DUAL_QUALITY_ATTESTATION_REQUIRED', 'Fresh quality evidence requires a daemon-owned runner in the current daemon process');
                    }
                    const registeredCommands = qualityValidationCommands(derived);
                    const expectedQualityPlan = buildQualityPlan(canonicalWorkspaceRoot, fsImpl, {
                        validationCommands: registeredCommands,
                    });
                    const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
                    const expectedArtifact = {
                        sessionId: derived.sessionId,
                        workspaceId: derived.workspaceId,
                        baseline: derived.currentBaseline,
                        planRevision: derived.planRevision,
                        policySha256: persistedUi.policySha256,
                        diffFingerprint: qe.diff_fingerprint,
                        cycleIndex: qe.cycle_index,
                        attempt: qe.attempt,
                        totalTasks: qe.total_tasks,
                        completedTaskIds: [...qe.completed_task_ids],
                        workspaceRoot: canonicalWorkspaceRoot,
                        commandPlan: expectedQualityPlan.commands,
                    };
                    const executionId = qe.provenance.execution_id;
                    const existingAnchor = derived.qualityExecutions?.[executionId] || null;
                    const trusted = await trustedQualityRunner({
                        mode: 'submit',
                        authorityDir,
                        workspaceRoot: canonicalWorkspaceRoot,
                        executionId,
                        qualityEvidence: qe,
                        expected: expectedArtifact,
                        ...(existingAnchor ? { executionAttestation: existingAnchor } : {}),
                    });
                    if (!trusted || trusted.execution_id !== executionId
                        || !digestEqual(trusted.artifact_sha256, qe.evidence_sha256)) {
                        return sendError(res, 400, 'DUAL_QUALITY_ATTESTATION_INVALID', 'Daemon-owned quality runner did not attest the submitted execution and artifact hash');
                    }
                    const verifiedArtifact = verifyQualityExecutionArtifact({
                        authorityDir,
                        qualityEvidence: qe,
                        fsImpl,
                        expected: expectedArtifact,
                    });
                    if (!digestEqual(verifiedArtifact.sha256, trusted.artifact_sha256)
                        || !digestEqual(verifiedArtifact.sha256, qe.evidence_sha256)) {
                        return sendError(res, 400, 'DUAL_QUALITY_ATTESTATION_INVALID', 'Quality artifact bytes changed after daemon-owned execution');
                    }
                    const binding = qualityExecutionBinding(expectedArtifact, executionId, verifiedArtifact.sha256);
                    if (existingAnchor) {
                        const currentAnchor = authorityStore.derive().qualityExecutions?.[executionId];
                        if (!sameQualityExecutionBinding(existingAnchor, binding)
                            || !sameQualityExecutionBinding(currentAnchor, binding)) {
                            return sendError(res, 400, 'DUAL_QUALITY_ATTESTATION_INVALID', 'Durable quality execution attestation does not match submitted evidence');
                        }
                    } else {
                        const after = authorityStore.derive();
                        const afterPolicy = after.plan?.acceptance_policy || after.plan?.acceptancePolicy;
                        const afterTaskIds = Object.keys(after.tasks || {});
                        const afterCompletedIds = afterTaskIds.filter((taskId) => after.tasks[taskId]?.state === 'TASK_VERIFIED');
                        const afterCommands = qualityValidationCommands(after);
                        const afterPlan = buildQualityPlan(canonicalWorkspaceRoot, fsImpl, { validationCommands: afterCommands });
                        if (after.sessionId !== expectedArtifact.sessionId
                            || after.workspaceId !== expectedArtifact.workspaceId
                            || after.planRevision !== expectedArtifact.planRevision
                            || !sameJsonValue(after.currentBaseline, expectedArtifact.baseline)
                            || !afterPolicy || !digestEqual(hashAcceptancePolicy(afterPolicy), expectedArtifact.policySha256)
                            || afterTaskIds.length !== expectedArtifact.totalTasks
                            || !sameOrderedValues(afterCompletedIds, expectedArtifact.completedTaskIds)
                            || !sameJsonValue(afterPlan.commands, expectedArtifact.commandPlan)) {
                            return sendError(res, 400, 'DUAL_QUALITY_ATTESTATION_INVALID',
                                'Session, plan, policy, task, or command identity changed during daemon-owned quality verification');
                        }
                        let postExecutionFingerprint;
                        if (after.currentBaseline?.kind === 'snapshot') {
                            const initialSnapshot = readInitialSnapshot({
                                authorityDir,
                                sessionId: after.sessionId,
                                workspaceId: after.workspaceId,
                                workspaceRoot: canonicalWorkspaceRoot,
                                fsImpl,
                                cryptoImpl,
                            });
                            const { baseline: snapBaseline, excludedPaths } = configuredSnapshotBaseline();
                            postExecutionFingerprint = snapBaseline.fingerprint(
                                initialSnapshot.identity,
                                initialSnapshot.manifest,
                                { excludedPaths }
                            ).patchSha256;
                        } else {
                            postExecutionFingerprint = captureDiffFingerprint({
                                repoRoot: canonicalWorkspaceRoot,
                                baseCommit: after.currentBaseline?.id,
                                excludedPaths: ['.omni'],
                            }).patchSha256;
                        }
                        if (!digestEqual(postExecutionFingerprint, currentQualityFingerprint)) {
                            return sendError(res, 400, 'DUAL_QUALITY_SOURCE_DRIFT', 'Source diff fingerprint changed during daemon-owned quality execution');
                        }
                        appendQualityExecutionAttestation(authorityStore, binding);
                    }
                } catch (artifactError) {
                    return sendError(
                        res,
                        400,
                        artifactError.code || 'DUAL_QUALITY_ARTIFACT_INVALID',
                        artifactError.message || 'Quality execution artifact validation failed'
                    );
                }
                const qualityLedger = createQualityLedger({
                    authorityStore,
                    readDiffFingerprint: () => currentQualityFingerprint,
                });

                qualityLedger.recordCycle(qe);
                derived = authorityStore.derive();
                // F18b: a session acceptance check of kind command takes the result of
                // its command in this daemon-run cycle, bound to the cycle's fingerprint.
                const recordedPolicy = derived.plan?.acceptance_policy || derived.plan?.acceptancePolicy;
                for (const check of (recordedPolicy?.checks || []).filter((c) => c.phase === 'session' && c.kind === 'command' && c.command)) {
                    const commandGate = qe.gate_results.find((gate) => gate.id === registeredCommandId(check.command));
                    if (!commandGate) continue;
                    const gateId = `acceptance-${check.id}`;
                    const prior = derived.gates?.[gateId];
                    if (prior && prior.status === commandGate.status && prior.evidence_sha256 === qe.evidence_sha256) continue;
                    authorityStore.append({ schema_version: 2, type: 'gate.result', gate_id: gateId, status: commandGate.status,
                        cycle_index: qe.cycle_index, evidence_sha256: qe.evidence_sha256,
                        details: { source: 'quality_cycle', diff_fingerprint: qe.diff_fingerprint, command_id: commandGate.id },
                        reason: `Session command check ${commandGate.status.toLowerCase()} in quality cycle ${qe.cycle_index}` });
                }
                derived = authorityStore.derive();
            } catch (err) {
                return sendError(res, 400, 'DUAL_QUALITY_ERROR', `Failed to record quality cycle: ${err.message}`);
            }
        }

        const measureUiSourceFingerprint = () => {
            if (derived.currentBaseline?.kind === 'snapshot') {
                const initialSnapshot = readInitialSnapshot({
                    authorityDir: path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority'),
                    sessionId: derived.sessionId,
                    workspaceId: derived.workspaceId,
                    workspaceRoot: canonicalWorkspaceRoot,
                    fsImpl,
                    cryptoImpl,
                });
                const { baseline: snapBaseline, excludedPaths } = configuredSnapshotBaseline();
                return snapBaseline.fingerprint(initialSnapshot.identity, initialSnapshot.manifest, { excludedPaths }).patchSha256;
            }
            return captureDiffFingerprint({
                repoRoot: canonicalWorkspaceRoot,
                baseCommit: derived.currentBaseline?.id,
                excludedPaths: ['.omni'],
            }).patchSha256;
        };

        // 2b. F17: ui_measure asks the daemon to measure once with its own browser
        // runner and record that evidence. Nothing is measured twice, so pixels that
        // differ between runs cannot fail the attestation.
        if (params.ui_measure === true && !params.ui_evidence) {
            if (!trustedUiAdapter) {
                return sendError(res, 400, 'DUAL_UI_ATTESTATION_REQUIRED', 'This daemon has no browser adapter for UI measurement');
            }
            try {
                const persistedUi = persistedUiRequirement(derived);
                if (!persistedUi.policySha256) {
                    return sendError(res, 400, 'DUAL_UI_POLICY_REQUIRED', 'Legacy session has no persisted acceptance policy; create a new run with explicit UI policy for new UI evidence');
                }
                const adapterResult = await trustedUiAdapter({
                    authorityDir: path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority'),
                    workspaceRoot: canonicalWorkspaceRoot,
                    sessionId: derived.sessionId,
                    requirement: persistedUi.requirement,
                    policySha256: persistedUi.policySha256,
                    sourceFingerprint: measureUiSourceFingerprint(),
                    viewports: [...persistedUi.requirement.viewport_widths],
                });
                if (!adapterResult?.evidence) {
                    return sendError(res, 400, 'DUAL_UI_ATTESTATION_INVALID', 'Daemon-owned browser adapter returned no evidence');
                }
                const evidence = adapterResult.evidence;
                if (evidence.runtime_status === 'AVAILABLE') {
                    trustedUiExecutions.set(`${derived.sessionId}:${evidence.evidence_sha256}`, Object.freeze({
                        evidence_sha256: evidence.evidence_sha256,
                        evidence_binding_sha256: sha256Json(stableJsonValue(evidence), cryptoImpl),
                        artifact_hashes: Object.freeze([...evidence.artifact_hashes]),
                        artifact_paths: Object.freeze([...adapterResult.artifact_paths]),
                    }));
                }
                params.ui_evidence = { requirement: persistedUi.requirement, evidence };
            } catch (err) {
                return sendError(res, 400, err.code || 'DUAL_UI_GATE_ERROR', `UI measurement failed: ${err.message}`);
            }
        }

        // 3. Process optional ui_evidence
        if (params.ui_evidence && typeof params.ui_evidence === 'object') {
            let ue;
            try {
                ue = parseContract(UiEvidenceSchema, params.ui_evidence, 'ui_evidence');
            } catch (err) {
                return sendError(res, 400, 'DUAL_UI_GATE_INVALID_SCHEMA', `ui_evidence schema validation failed: ${err.message}`);
            }

            try {
                const persistedUi = persistedUiRequirement(derived);
                if (!persistedUi.policySha256) {
                    return sendError(res, 400, 'DUAL_UI_POLICY_REQUIRED', 'Legacy session has no persisted acceptance policy; create a new run with explicit UI policy for new UI evidence');
                }
                const expected = persistedUi.requirement;
                if (ue.requirement.gate_id !== expected.gate_id
                    || ue.requirement.required !== expected.required
                    || ue.requirement.reduced_motion_required !== expected.reduced_motion_required
                    || !sameOrderedValues(ue.requirement.viewport_widths, expected.viewport_widths)) {
                    return sendError(res, 400, 'DUAL_UI_POLICY_MISMATCH', 'UI requirement must exactly match the persisted acceptance policy');
                }
                if (!digestEqual(ue.evidence.policy_sha256, persistedUi.policySha256)
                    || !sameOrderedValues(ue.evidence.requested_viewports, expected.viewport_widths)) {
                    return sendError(res, 400, 'DUAL_UI_BINDING_MISMATCH', 'UI evidence policy hash or requested viewports do not match persisted authority');
                }
                const measuredFingerprint = measureUiSourceFingerprint();
                if (!digestEqual(ue.evidence.source_fingerprint, measuredFingerprint)) {
                    return sendError(res, 400, 'DUAL_UI_BINDING_MISMATCH', 'UI evidence source fingerprint does not match the measured workspace');
                }
                if (ue.evidence.runtime_status === 'AVAILABLE') {
                    if (!trustedUiAdapter) {
                        return sendError(res, 400, 'DUAL_UI_ATTESTATION_REQUIRED', 'AVAILABLE UI evidence requires a daemon-owned browser adapter in the current daemon process');
                    }
                    const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
                    const evidenceKey = `${derived.sessionId}:${ue.evidence.evidence_sha256}`;
                    let trusted = trustedUiExecutions.get(evidenceKey);
                    if (!trusted) {
                        const adapterResult = await trustedUiAdapter({
                            authorityDir,
                            workspaceRoot: canonicalWorkspaceRoot,
                            sessionId: derived.sessionId,
                            requirement: expected,
                            policySha256: persistedUi.policySha256,
                            sourceFingerprint: measuredFingerprint,
                            viewports: [...expected.viewport_widths],
                        });
                        if (!adapterResult || !sameJsonValue(adapterResult.evidence, ue.evidence)) {
                            return sendError(res, 400, 'DUAL_UI_ATTESTATION_INVALID', 'Daemon-owned browser adapter evidence does not match the submitted UI evidence');
                        }
                        const evidenceData = {
                            runtime_status: ue.evidence.runtime_status,
                            policy_sha256: ue.evidence.policy_sha256,
                            source_fingerprint: ue.evidence.source_fingerprint,
                            requested_viewports: ue.evidence.requested_viewports,
                            viewports: ue.evidence.viewports,
                            reduced_motion: ue.evidence.reduced_motion,
                        };
                        const expectedEvidenceSha256 = sha256Json({ evidenceData, artifactHashes: ue.evidence.artifact_hashes }, cryptoImpl);
                        if (!digestEqual(expectedEvidenceSha256, ue.evidence.evidence_sha256)) {
                            return sendError(res, 400, 'DUAL_UI_ATTESTATION_INVALID', 'UI evidence digest does not bind the adapter measurements and artifact hashes');
                        }
                        const artifactHashes = verifyTrustedUiArtifacts({
                            authorityDir,
                            artifactPaths: adapterResult.artifact_paths,
                            expectedHashes: ue.evidence.artifact_hashes,
                            fsImpl,
                            cryptoImpl,
                        });
                        trusted = Object.freeze({
                            evidence_sha256: ue.evidence.evidence_sha256,
                            evidence_binding_sha256: sha256Json(stableJsonValue(ue.evidence), cryptoImpl),
                            artifact_hashes: Object.freeze([...artifactHashes]),
                            artifact_paths: Object.freeze([...adapterResult.artifact_paths]),
                        });
                        trustedUiExecutions.set(evidenceKey, trusted);
                    } else {
                        if (!digestEqual(trusted.evidence_binding_sha256, sha256Json(stableJsonValue(ue.evidence), cryptoImpl))) {
                            return sendError(res, 400, 'DUAL_UI_ATTESTATION_INVALID', 'UI replay payload differs from the daemon-attested adapter evidence');
                        }
                        verifyTrustedUiArtifacts({
                            authorityDir,
                            artifactPaths: trusted.artifact_paths,
                            expectedHashes: trusted.artifact_hashes,
                            fsImpl,
                            cryptoImpl,
                        });
                    }
                }
                recordUiEvidence({
                    authorityStore,
                    requirement: ue.requirement,
                    evidence: ue.evidence,
                });
                derived = authorityStore.derive();
            } catch (err) {
                return sendError(res, 400, err.code || 'DUAL_UI_GATE_ERROR', `Failed to record UI evidence: ${err.message}`);
            }
        }

        // If already VERIFIED: validate accepted snapshot/drift and return idempotently
        if (derived.sessionState === 'VERIFIED') {
            if (derived.currentBaseline && derived.currentBaseline.kind === 'snapshot') {
                const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
                let initialSnapshot;
                try {
                    initialSnapshot = readInitialSnapshot({
                        authorityDir,
                        sessionId: derived.sessionId,
                        workspaceId: derived.workspaceId,
                        workspaceRoot: canonicalWorkspaceRoot,
                        fsImpl,
                        cryptoImpl,
                    });
                } catch (err) {
                    return sendResult(res, 200, {
                        verified: false,
                        session_state: 'VERIFIED',
                        blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), `INITIAL_SNAPSHOT_INVALID: ${err.message}`],
                    });
                }

                const authTasks = Object.keys(derived.tasks || {}).sort();
                let accepted;
                try {
                    accepted = readAcceptedSnapshot({
                        authorityDir,
                        sessionId: derived.sessionId,
                        workspaceId: derived.workspaceId,
                        workspaceRoot: canonicalWorkspaceRoot,
                        planRevision: derived.planRevision,
                        completedTasks: authTasks,
                        fsImpl,
                        cryptoImpl,
                    });
                } catch (err) {
                    return sendResult(res, 200, {
                        verified: false,
                        session_state: 'VERIFIED',
                        blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), `ACCEPTED_SNAPSHOT_INVALID: ${err.message}`],
                    });
                }

                // Require accepted completed tasks exactly equal authoritative sorted tasks
                if (
                    accepted.completed_tasks.length !== authTasks.length ||
                    !accepted.completed_tasks.every((t, i) => t === authTasks[i])
                ) {
                    return sendResult(res, 200, {
                        verified: false,
                        session_state: 'VERIFIED',
                        blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), 'ACCEPTED_SNAPSHOT_TASKS_MISMATCH: accepted completed tasks do not match authoritative tasks'],
                    });
                }

                // Require accepted identity equals a fresh current capture
                const { baseline: snapBaseline, excludedPaths } = configuredSnapshotBaseline();
                const currentSnap = snapBaseline.capture();
                if (currentSnap.identity.id !== accepted.identity.id) {
                    return sendResult(res, 200, {
                        verified: false,
                        session_state: 'VERIFIED',
                        blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), 'WORKSPACE_DRIFT_AFTER_VERIFIED: workspace modified after verification'],
                    });
                }

                // Recompute diff purely from initial + accepted manifest and require it equals accepted diff
                let recomputedDiff;
                try {
                    recomputedDiff = computeSnapshotManifestFingerprint(
                        initialSnapshot.identity,
                        initialSnapshot.manifest,
                        accepted.identity,
                        accepted.manifest,
                        { cryptoImpl, excludedPaths }
                    );
                } catch (err) {
                    return sendResult(res, 200, {
                        verified: false,
                        session_state: 'VERIFIED',
                        blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), `ACCEPTED_SNAPSHOT_DIFF_FAILED: ${err.message}`],
                    });
                }

                if (recomputedDiff.patchSha256 !== accepted.diff_fingerprint) {
                    return sendResult(res, 200, {
                        verified: false,
                        session_state: 'VERIFIED',
                        blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), 'ACCEPTED_SNAPSHOT_DIFF_MISMATCH: accepted diff fingerprint does not match recomputed manifest diff'],
                    });
                }

                // Reconstruct receipt through shared helper and require it equals both authority receipt and accepted receipt
                const reconstructedReceiptObj = buildReceiptObject({
                    sessionId: derived.sessionId,
                    workspaceId: derived.workspaceId,
                    planRevision: derived.planRevision,
                    currentBaseline: derived.currentBaseline,
                    completedTasks: authTasks,
                    diffFingerprint: accepted.diff_fingerprint,
                    acceptedSnapshotIdentity: accepted.identity,
                });
                const reconstructedReceiptSha = computeReceiptSha256(reconstructedReceiptObj, cryptoImpl);
                const authReceiptSha = derived.receipt?.receipt_sha256 || derived.receipt?.receiptSha256;

                if (accepted.receipt_sha256 !== authReceiptSha || reconstructedReceiptSha !== authReceiptSha) {
                    return sendResult(res, 200, {
                        verified: false,
                        session_state: 'VERIFIED',
                        blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), 'ACCEPTED_SNAPSHOT_RECEIPT_MISMATCH: accepted receipt does not match authoritative receipt'],
                    });
                }
            } else if (derived.currentBaseline && derived.currentBaseline.kind === 'git') {
                try {
                    const ws = resolveWorkspace(canonicalWorkspaceRoot);
                    if (ws.head !== derived.currentBaseline.id) {
                        return sendResult(res, 200, {
                            verified: false,
                            session_state: 'VERIFIED',
                            blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), 'WORKSPACE_DRIFT_AFTER_VERIFIED: workspace modified after verification (HEAD moved)'],
                        });
                    }

                    const allEvents = authorityStore.readEvents();
                    const lastCycle = [...allEvents].reverse().find(e => e.type === 'gate.result' && typeof e.gate_id === 'string' && e.gate_id.startsWith('quality-cycle-'));
                    const acceptedDiffFingerprint = lastCycle?.details?.diff_fingerprint;

                    if (acceptedDiffFingerprint) {
                        const currentDiffFingerprint = captureDiffFingerprint({
                            repoRoot: canonicalWorkspaceRoot,
                            baseCommit: derived.currentBaseline.id,
                            excludedPaths: ['.omni'],
                        }).patchSha256;

                        if (currentDiffFingerprint !== acceptedDiffFingerprint) {
                            return sendResult(res, 200, {
                                verified: false,
                                session_state: 'VERIFIED',
                                blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), 'WORKSPACE_DRIFT_AFTER_VERIFIED: workspace modified after verification'],
                            });
                        }
                    }
                } catch (err) {
                    return sendResult(res, 200, {
                        verified: false,
                        session_state: 'VERIFIED',
                        blockers: [...(coverageError ? ['SPEC_COVERAGE_REQUIRED'] : []), `WORKSPACE_DRIFT_CHECK_FAILED: ${err.message}`],
                    });
                }
            }

            const terminalLeaseBlockers = coverageError ? ['SPEC_COVERAGE_REQUIRED'] : [];
            for (const lease of Object.values(derived.leases || {})) {
                if (lease.status === 'active') {
                    terminalLeaseBlockers.push(
                        `ACTIVE_LEASE: lease ${lease.lease_id} for task ${lease.task_id} is active`
                    );
                } else if (lease.status === 'expired' && !lease.released_at && !lease.releasedAt) {
                    terminalLeaseBlockers.push(
                        `EXPIRED_UNRELEASED_LEASE: lease ${lease.lease_id} for task ${lease.task_id} expired without durable release`
                    );
                }
            }
            if (terminalLeaseBlockers.length > 0) {
                return sendResult(res, 200, {
                    verified: false,
                    session_state: 'VERIFIED',
                    blockers: terminalLeaseBlockers,
                    ...(coverageError ? { code: 'SPEC_COVERAGE_REQUIRED', coverage: coverageError.details } : {}),
                });
            }

            return sendResult(res, 200, {
                verified: true,
                session_state: 'VERIFIED',
                receipt: derived.receipt,
                receipt_sha256: derived.receipt?.receipt_sha256 || derived.receipt?.receiptSha256,
                blockers: [],
            });
        }

        const blockers = coverageError ? ['SPEC_COVERAGE_REQUIRED'] : [];

        // 4. Baseline check: baseline must exist
        if (!derived.currentBaseline || !derived.currentBaseline.id) {
            blockers.push('NO_BASELINE: session has no valid baseline');
        }

        // 5. All registered tasks must be TASK_VERIFIED
        const taskIds = Object.keys(derived.tasks || {});
        if (taskIds.length === 0) {
            blockers.push('NO_TASKS_REGISTERED: plan contains no tasks');
        } else {
            for (const tid of taskIds) {
                const task = derived.tasks[tid];
                if (task.state !== 'TASK_VERIFIED') {
                    blockers.push(`TASK_UNVERIFIED: task ${tid} is in state ${task.state}`);
                }
                if (task.owner === 'agy') {
                    if (task.verdict !== 'SUCCESS' || !task.diff_fingerprint) {
                        blockers.push(`DELEGATION_EVIDENCE_MISSING: agy task ${tid} lacks validated worker delegation evidence`);
                    }
                    if (task.verified_by !== 'codex' && task.verifiedBy !== 'codex') {
                        blockers.push(`CODEX_QC_MISSING: agy task ${tid} lacks Codex QC verification`);
                    }
                    const delGate = derived.gates ? derived.gates[`delegation-${tid}`] : null;
                    if (!delGate || delGate.status !== 'PASSED') {
                        blockers.push(`DELEGATION_GATE_UNMET: delegation gate for task ${tid} is not PASSED`);
                    }
                    const scopeGate = derived.gates ? derived.gates[`scope-${tid}`] : null;
                    if (!scopeGate || scopeGate.status !== 'PASSED') {
                        blockers.push(`SCOPE_GATE_UNMET: scope gate for task ${tid} is not PASSED`);
                    }
                    const reviewGate = derived.gates ? derived.gates[`review-${tid}`] : null;
                    if (!reviewGate || reviewGate.status !== 'PASSED') {
                        blockers.push(`REVIEW_GATE_UNMET: review gate for task ${tid} is not PASSED`);
                    }
                }
            }
        }

        // 5b. Acceptance correction checks
        if (derived.activeAcceptanceCorrection) {
            blockers.push(`ACCEPTANCE_CORRECTION_ACTIVE: correction ${derived.activeAcceptanceCorrection.correctionId} is currently active for task ${derived.activeAcceptanceCorrection.taskId}`);
        }
        for (const tid of taskIds) {
            const taskCorrections = (derived.acceptanceCorrections || []).filter((c) => c.taskId === tid);
            if (taskCorrections.length > 0) {
                const latestCorr = taskCorrections[taskCorrections.length - 1];
                if (latestCorr.status !== 'PASSED') {
                    blockers.push(`ACCEPTANCE_CORRECTION_FAILED: task ${tid} acceptance correction (attempt ${latestCorr.attempt}) failed: ${latestCorr.summary}`);
                }
            }
        }

        // 6. No active or expired unreleased lease
        for (const lease of Object.values(derived.leases || {})) {
            if (lease.status === 'active') {
                blockers.push(
                    `ACTIVE_LEASE: lease ${lease.lease_id} for task ${lease.task_id} is active`
                );
            } else if (lease.status === 'expired' && !lease.released_at && !lease.releasedAt) {
                blockers.push(
                    `EXPIRED_UNRELEASED_LEASE: lease ${lease.lease_id} for task ${lease.task_id} expired without durable release`
                );
            }
        }

        // 7. Quality completion evaluation (3 PASSED cycles correlated to plan/tasks)
        let currentDiffFingerprint;
        let capturedSnapshot = null;
        if (derived.currentBaseline) {
            try {
                if (derived.currentBaseline.kind === 'snapshot') {
                    const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
                    const initialSnapshot = readInitialSnapshot({
                        authorityDir,
                        sessionId: derived.sessionId,
                        workspaceId: derived.workspaceId,
                        workspaceRoot: canonicalWorkspaceRoot,
                        fsImpl,
                        cryptoImpl,
                    });
                    const { baseline: snapBaseline, excludedPaths } = configuredSnapshotBaseline();
                    capturedSnapshot = snapBaseline.capture();
                    const diffInfo = computeSnapshotManifestFingerprint(
                        initialSnapshot.identity,
                        initialSnapshot.manifest,
                        capturedSnapshot.identity,
                        capturedSnapshot.manifest,
                        { cryptoImpl, excludedPaths }
                    );
                    currentDiffFingerprint = diffInfo.patchSha256;
                } else {
                    currentDiffFingerprint = captureDiffFingerprint({
                        repoRoot: canonicalWorkspaceRoot,
                        baseCommit: derived.currentBaseline.id,
                        excludedPaths: ['.omni'],
                    }).patchSha256;
                }
            } catch (err) {
                blockers.push(`DIFF_MEASUREMENT_FAILED: ${err.message}`);
            }
        }

        const totalPlanTasks = derived.plan?.total_tasks || derived.plan?.totalTasks || taskIds.length;
        const qualityEval = evaluateQualityCompletion({
            allEvents: authorityStore.readEvents(),
            totalTasks: totalPlanTasks,
            planRevision: derived.planRevision,
            diffFingerprint: currentDiffFingerprint,
            derivedTasks: derived.tasks || {},
            sessionId: derived.sessionId,
            workspaceId: derived.workspaceId,
            baseline: derived.currentBaseline,
            policySha256: derived.plan?.acceptance_policy_sha256
                || derived.plan?.acceptancePolicySha256
                || (derived.plan?.acceptance_policy ? hashAcceptancePolicy(derived.plan.acceptance_policy) : null)
                || (derived.plan?.acceptancePolicy ? hashAcceptancePolicy(derived.plan.acceptancePolicy) : null),
            qualityExecutions: derived.qualityExecutions,
            requireGeneration: true,
        });
        if (!qualityEval.passed) {
            for (const b of qualityEval.blockers) {
                blockers.push(b);
            }
        }

        // UI authority comes from the persisted acceptance policy, never from
        // runtime capability or a caller-provided requirement downgrade.
        const persistedUi = persistedUiRequirement(derived);
        const uiGate = derived.gates?.[CANONICAL_UI_GATE_ID];
        if (persistedUi.requirement.required && !uiGate) {
            blockers.push(persistedUi.legacyFallback
                ? 'UI_EVIDENCE_MISSING: legacy session has no explicit UI policy; required fallback cannot be satisfied implicitly'
                : 'UI_EVIDENCE_MISSING: persisted UI policy requires evidence before completion');
        } else if (uiGate) {
            const binding = uiGate.details || {};
            if (!persistedUi.policySha256
                || !digestEqual(binding.policy_sha256, persistedUi.policySha256)
                || !digestEqual(binding.source_fingerprint, currentDiffFingerprint)
                || !sameOrderedValues(binding.requested_viewports, persistedUi.requirement.viewport_widths)
                || binding.required !== persistedUi.requirement.required
                || binding.reduced_motion_required !== persistedUi.requirement.reduced_motion_required) {
                blockers.push('UI_EVIDENCE_STALE: recorded UI gate is not bound to the current policy and source fingerprint');
            }
        }

        // 8. Mandatory gates evaluation using evaluateMandatoryGates
        const allGates = Object.values(derived.gates || {}).map((g) => ({
            id: g.gate_id,
            required: g.details?.required !== false,
            status: g.status,
            ...(g.reason ? { reason: g.reason } : {}),
        }));
        if (allGates.length === 0) {
            blockers.push('MANDATORY_GATES_EMPTY: No quality or mandatory gates recorded');
        } else {
            try {
                const gateEval = evaluateMandatoryGates(allGates);
                if (gateEval.verdict !== 'PASSED') {
                    for (const b of gateEval.blockers) {
                        blockers.push(`MANDATORY_GATE_UNMET: gate ${b.id} ended with status ${b.status}: ${b.reason}`);
                    }
                }
            } catch (err) {
                blockers.push(`MANDATORY_GATES_ERROR: ${err.message}`);
            }
        }

        // 8b. Acceptance Policy evaluation for session-phase checks
        const sessionPolicy = derived.plan?.acceptance_policy || derived.plan?.acceptancePolicy;
        if (sessionPolicy && Array.isArray(sessionPolicy.checks)) {
            const sessionChecks = sessionPolicy.checks.filter((c) => c.phase === 'session');
            if (sessionChecks.length > 0) {
                const checkResults = [];
                for (const check of sessionChecks) {
                    const matchingGate = derived.gates?.[check.id] || derived.gates?.[`acceptance-${check.id}`];
                    if (matchingGate) {
                        const reviewBindingValid = check.kind === 'command'
                            // F18b: a command result counts only for the source it ran on.
                            ? matchingGate.details?.source === 'quality_cycle' && matchingGate.details?.diff_fingerprint === currentDiffFingerprint
                            : (matchingGate.details?.review_phase === 'post_integration'
                                && matchingGate.details?.result_sha256 === currentDiffFingerprint
                                && matchingGate.details?.policy_sha256 === hashAcceptancePolicy(sessionPolicy));
                        const status = matchingGate.status === 'PASSED' && reviewBindingValid ? 'PASS'
                            : (matchingGate.status === 'FAILED' ? 'FAIL'
                                : (matchingGate.status === 'BLOCKED' ? 'BLOCKED' : 'UNAVAILABLE'));
                        checkResults.push({
                            check_id: check.id,
                            status,
                            findings: reviewBindingValid
                                ? (matchingGate.reason ? [matchingGate.reason] : [])
                                : ['Acceptance review evidence is stale or not bound to the current fingerprint'],
                        });
                    }
                }
                const sessionEval = evaluateSessionAcceptance(sessionPolicy, checkResults);
                if (sessionEval.status !== 'PASSED') {
                    if (sessionEval.missing && sessionEval.missing.length) {
                        blockers.push(`SESSION_ACCEPTANCE_MISSING: missing session acceptance checks: ${sessionEval.missing.join(', ')}`);
                    }
                    if (sessionEval.failed && sessionEval.failed.length) {
                        blockers.push(`SESSION_ACCEPTANCE_FAILED: failed session acceptance checks: ${sessionEval.failed.map((f) => `${f.check_id} (${f.status})`).join(', ')}`);
                    }
                }
            }
        }

        // 9. Session state check: if blockers exist, report not verified
        if (blockers.length > 0) {
            return sendResult(res, 200, {
                verified: false,
                session_state: derived.sessionState,
                blockers,
                ...(coverageError ? { code: 'SPEC_COVERAGE_REQUIRED', coverage: coverageError.details } : {}),
            });
        }

        // 10. Zero blockers! Derive receipt
        const sortedTaskIds = [...taskIds].sort();
        const receiptObj = buildReceiptObject({
            sessionId: derived.sessionId,
            workspaceId: derived.workspaceId,
            planRevision: derived.planRevision,
            currentBaseline: derived.currentBaseline,
            completedTasks: sortedTaskIds,
            diffFingerprint: currentDiffFingerprint,
            acceptedSnapshotIdentity: capturedSnapshot ? capturedSnapshot.identity : undefined,
        });
        const receiptSha256 = computeReceiptSha256(receiptObj, cryptoImpl);

        // For snapshot baseline: atomically persist and validate accepted-snapshot.json BEFORE appending session.verified
        if (derived.currentBaseline && derived.currentBaseline.kind === 'snapshot') {
            try {
                const authorityDir = path.join(canonicalWorkspaceRoot, '.omni', 'runs', 'dual-authority');
                writeAcceptedSnapshot({
                    authorityDir,
                    sessionId: derived.sessionId,
                    workspaceId: derived.workspaceId,
                    workspaceRoot: canonicalWorkspaceRoot,
                    planRevision: derived.planRevision,
                    completedTasks: sortedTaskIds,
                    diffFingerprint: currentDiffFingerprint,
                    receiptSha256,
                    identity: capturedSnapshot.identity,
                    manifest: capturedSnapshot.manifest,
                    fsImpl,
                    cryptoImpl,
                });

                const verifiedAccepted = readAcceptedSnapshot({
                    authorityDir,
                    sessionId: derived.sessionId,
                    workspaceId: derived.workspaceId,
                    workspaceRoot: canonicalWorkspaceRoot,
                    planRevision: derived.planRevision,
                    receiptSha256,
                    diffFingerprint: currentDiffFingerprint,
                    completedTasks: sortedTaskIds,
                    identity: capturedSnapshot.identity,
                    fsImpl,
                    cryptoImpl,
                });

                const recomputedReceiptObj = buildReceiptObject({
                    sessionId: verifiedAccepted.session_id,
                    workspaceId: verifiedAccepted.workspace_id,
                    planRevision: verifiedAccepted.plan_revision,
                    currentBaseline: derived.currentBaseline,
                    completedTasks: verifiedAccepted.completed_tasks,
                    diffFingerprint: verifiedAccepted.diff_fingerprint,
                    acceptedSnapshotIdentity: verifiedAccepted.identity,
                });
                const recomputedReceiptSha = computeReceiptSha256(recomputedReceiptObj, cryptoImpl);

                if (recomputedReceiptSha !== receiptSha256) {
                    throw new Error('Accepted snapshot receipt recomputation mismatch');
                }
            } catch (snapErr) {
                return sendResult(res, 200, {
                    verified: false,
                    session_state: derived.sessionState,
                    blockers: [`SNAPSHOT_CAPTURE_FAILED: ${snapErr.message}`],
                });
            }
        }

        try {
            authorityStore.append({
                schema_version: 2,
                type: 'session.verified',
                from_state: 'ACCEPTANCE',
                to_state: 'VERIFIED',
                receipt_sha256: receiptSha256,
                completed_tasks: sortedTaskIds,
            });
        } catch (err) {
            return sendResult(res, 200, {
                verified: false,
                session_state: derived.sessionState,
                blockers: [`VERIFICATION_APPEND_FAILED: ${err.message}`],
            });
        }

        derived = authorityStore.derive();
        return sendResult(res, 200, {
            verified: true,
            session_state: 'VERIFIED',
            receipt: derived.receipt,
            receipt_sha256: receiptSha256,
            blockers: [],
        });
    }

    function handleDaemonStop(res) {
        sendResult(res, 200, {
            success: true,
            message: 'Daemon stopping',
        });
        setImmediate(() => {
            closeServer();
        });
    }

    let serverListening = false;
    let actualPort = 0;
    let tmpDiscoveryPath = null;
    let discoveryWritten = false;
    const discoveryPath = path.join(runtimeDir, 'daemon.json');

    try {
        // Start listening on 127.0.0.1
        await new Promise((resolve, reject) => {
            server.on('error', reject);
            server.listen(port, '127.0.0.1', () => {
                server.removeListener('error', reject);
                serverListening = true;
                resolve();
            });
        });

        actualPort = server.address().port;

        // Attach endpoint to lock
        lockHandle.attachEndpoint({
            host: '127.0.0.1',
            port: actualPort,
        });

        // Write atomic discovery file
        const discoveryPayload = {
            protocol_version: 1,
            workspace_id: workspaceId,
            workspace_root: canonicalWorkspaceRoot,
            pid,
            started_at: startedAt,
            host: '127.0.0.1',
            port: actualPort,
            token,
        };
        tmpDiscoveryPath = path.join(
            runtimeDir,
            `daemon.json.tmp.${crypto.randomUUID ? crypto.randomUUID() : Math.random().toString(36).slice(2)}`
        );
        fsImpl.writeFileSync(tmpDiscoveryPath, JSON.stringify(discoveryPayload, null, 2) + '\n', {
            encoding: 'utf8',
            mode: 0o600,
        });
        fsImpl.renameSync(tmpDiscoveryPath, discoveryPath);
        discoveryWritten = true;
        scheduleContextReconciliation();
        tmpDiscoveryPath = null;
    } catch (startupErr) {
        if (tmpDiscoveryPath && fsImpl.existsSync(tmpDiscoveryPath)) {
            try {
                fsImpl.unlinkSync(tmpDiscoveryPath);
            } catch {
                // ignore
            }
        }
        if (discoveryWritten) {
            unlinkOwnDiscovery(discoveryPath, fsImpl, { pid, startedAt, workspaceId });
        }
        if (serverListening) {
            try {
                await new Promise((resolve) => server.close(resolve));
            } catch {
                // ignore
            }
        }
        if (lockHandle) {
            try {
                await lockHandle.release();
            } catch {
                // ignore
            }
        }
        throw startupErr;
    }

    let stopResolve;
    let closePromise;
    let stoppingResolve;
    // Resolves when shutdown begins, whatever started it (stop request, idle, lost lock).
    const stoppingPromise = new Promise((resolve) => { stoppingResolve = resolve; });
    const stoppedPromise = new Promise((resolve) => {
        stopResolve = resolve;
    });

    async function closeServer() {
        if (isStopped) {
            return closePromise || stoppedPromise;
        }
        isStopped = true;
        stoppingResolve();
        if (lockWatchdog) { clearInterval(lockWatchdog); lockWatchdog = null; }
        if (ioWatchdog) { clearInterval(ioWatchdog); ioWatchdog = null; }
        shutdownController.abort(Object.assign(new Error('Daemon is shutting down'), { code: 'DUAL_DAEMON_STOPPED' }));

        if (idleTimer) {
            clearInterval(idleTimer);
            idleTimer = null;
        }

        const httpDrain = new Promise(resolve => server.close(resolve));
        closePromise = (async () => {
            // Detached implement and reviewer children must close before ownership
            // is released or discussion quiescence is asserted.
            await workerDrain;
            await reviewerDrain;
            if (discussionHost) await discussionHost.closeAll();
            await httpDrain;
            unlinkOwnDiscovery(discoveryPath, fsImpl, { pid, startedAt, workspaceId });
            try { await lockHandle.release(); } catch { /* Preserve existing release semantics. */ }
            // The store object may outlive this daemon in the same process (tests, embedders);
            // the omni-daemon process itself exits once stopped resolves.
            // A daemon that lost its lock keeps the ledger closed to the end.
            if (!lockWasLost && typeof authorityStore.setWriteGuard === 'function') authorityStore.setWriteGuard(null);
            stopResolve();
        })();
        await closePromise;
        return stoppedPromise;
    }

    lockWatchdog = setInterval(() => {
        if (isStopped || !lockLost()) return;
        lockWasLost = true;
        logDaemonDiagnostic('daemon.lock.lost', { pid, started_at: startedAt });
        if (typeof options.onLockLost === 'function') { try { options.onLockLost(); } catch { /* diagnostics only */ } }
        closeServer();
    }, lockCheckMs);
    lockWatchdog.unref?.();

    let ioFailures = 0;
    let ioProbing = false;
    const ioPromises = (fsImpl && fsImpl.promises) || fs.promises;
    ioWatchdog = setInterval(() => {
        if (isStopped || ioProbing) return;
        ioProbing = true;
        let settled = false;
        const answered = () => {
            if (settled) return;
            settled = true; ioProbing = false; ioFailures = 0;
            clearTimeout(deadline);
        };
        const deadline = setTimeout(() => {
            if (settled) return;
            settled = true; ioProbing = false;
            ioFailures += 1;
            logDaemonDiagnostic('daemon.io.slow', { failures: ioFailures, timeout_ms: ioTimeoutMs });
            if (ioFailures < 2 || isStopped) return;
            ioWedged = true;
            logDaemonDiagnostic('daemon.io.wedged', { pid, started_at: startedAt });
            if (typeof options.onIoWedged === 'function') { try { options.onIoWedged(); } catch { /* diagnostics only */ } }
            closeServer();
        }, ioTimeoutMs);
        deadline.unref?.();
        // Any answer, even an error, proves the threadpool still runs work.
        Promise.resolve().then(() => ioPromises.stat(runtimeDir)).then(answered, answered);
    }, ioCheckMs);
    ioWatchdog.unref?.();

    // Setup Idle Timer if requested
    if (idleTimeoutMs > 0) {
        idleTimer = setInterval(() => {
            if (isStopped) return;
            const now = Date.now();
            if (now - lastActivityTime >= idleTimeoutMs) {
                // Check if any active lease exists
                let hasActiveLease = false;
                try {
                    const derived = authorityStore.derive();
                    for (const lease of Object.values(derived.leases || {})) {
                        if (lease.status === 'active') {
                            hasActiveLease = true;
                            break;
                        }
                    }
                } catch {
                    // if store cannot be derived, fail safe and don't postpone blindly
                }

                if (hasActiveLease) {
                    // Active lease postpones shutdown
                    lastActivityTime = now;
                } else {
                    closeServer();
                }
            }
        }, Math.min(Math.max(10, Math.floor(idleTimeoutMs / 2)), 100));
    }

    return {
        address: {
            host: '127.0.0.1',
            port: actualPort,
        },
        workspaceId,
        workspaceRoot: canonicalWorkspaceRoot,
        runtimeDir,
        token,
        close: closeServer,
        stopped: stoppedPromise,
        stopping: stoppingPromise,
        lockLost: () => lockWasLost,
        ioWedged: () => ioWedged,
        get isStopped() {
            return isStopped;
        },
    };
}

module.exports = {
    DualDaemonServerError,
    createDaemonDiscussionHost,
    sharedDiscussionAdapters,
    daemonDiscussionOptions,
    discussionEnabledFromEnv,
    startDaemonServer,
    safeTokenCompare,
    verifyPlanArtifact,
    persistedUiRequirement,
};
