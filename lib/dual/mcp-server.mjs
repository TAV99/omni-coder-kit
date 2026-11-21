'use strict';

import fs from 'node:fs';
import path from 'node:path';
import process from 'node:process';
import { fileURLToPath } from 'node:url';
import { z } from 'zod';

import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';

import { createDaemonClient, DualDaemonClientError } from './daemon-client.js';
import { ISOLATED_QC_ACTIONS, deriveAuthorityTaskState, authorityNextAction, sessionNextAction, completionNextAction } from './next-action.js';
import {
    TaskIdSchema,
    GitObjectIdSchema,
    Sha256Schema,
    SessionStateSchema,
    BaselineIdentitySchema,
    TaskAuthorityStateSchema,
    GateStatusSchema,
    QualityEvidenceSchema,
    UiEvidenceSchema,
    TaskHandoffRejectionInputSchema,
    PlanOwnerSchema,
    ownerRole,
    ApprovalGateIdSchema,
    ApprovalPhaseSchema,
} from './contracts.js';
import {
    AcceptancePolicySchema,
    ReviewExecutionSchema,
    ReviewSubmissionSchema,
} from './acceptance-policy.js';

const MAX_SERIALIZED_BYTES = 16 * 1024; // 16 KiB
const MAX_STATUS_TASKS = 25;
const MAX_STATUS_GATES = 25;
const MAX_MISSING_REVIEW_CHECKS = MAX_STATUS_GATES;
const MAX_ACCEPTANCE_CHECKS = 1024;
const MAX_ALLOWED_FILES_PER_TASK = 10;
const MAX_COMPLETION_BLOCKERS = 25;
const MAX_BLOCKER_LENGTH = 128;
const MCP_REQUEST_TIMEOUT_MS = 15_000;
const MCP_PLAN_REGISTER_TIMEOUT_MS = 35_000;

// --------------------------------------------------------------------------
// Public Stable Error Code Map (Zero Leaks of Paths, Sessions, or Internals)
// --------------------------------------------------------------------------
const PUBLIC_ERROR_MESSAGES = {
    DUAL_WORKSPACE_MISMATCH: 'Workspace root does not match bound workspace',
    // Coverage approval refusals (found in the 2026-11-11 live run: hidden as DUAL_MCP_ERROR).
    STALE_COVERAGE: 'Approval session_id or workspace does not match current authority; use approve_with from omni_dual_coverage_inspect (workspace is the workspace_id, not a path)',
    COVERAGE_APPROVAL_CONFLICT: 'Coverage approval requires released execution leases; wait for the current lease to end',
    INVALID_APPROVAL: 'Coverage approval was rejected; see details.reason, re-run omni_dual_coverage_inspect and resubmit with its candidate_digest',
    DUAL_WORKSPACE_ROOT_INVALID: 'Workspace root must be an existing directory',
    DUAL_DAEMON_UNHEALTHY: 'Dual authority daemon is unhealthy or not running',
    DUAL_SESSION_MISMATCH: 'Session ID does not match active daemon session',
    DUAL_DISCOVERY_MISSING: 'Dual daemon is not running for this workspace; start it with: omni dual daemon start',
    DUAL_DISCOVERY_CORRUPT: 'Dual daemon discovery file is corrupt',
    DUAL_DISCOVERY_WORKSPACE_MISMATCH: 'Daemon workspace does not match bound workspace',
    DUAL_CLIENT_TIMEOUT: 'Daemon request timed out',
    DUAL_CLIENT_CONNECTION_REFUSED: 'Cannot connect to Dual authority daemon',
    DUAL_CLIENT_CONNECTION_ERROR: 'Failed to connect to Dual authority daemon',
    DUAL_CLIENT_MALFORMED_RESPONSE: 'Daemon returned a malformed response',
    DUAL_CLIENT_RESPONSE_TOO_LARGE: 'Daemon response exceeded size limit',
    DUAL_CLIENT_HTTP_ERROR: 'Daemon returned an HTTP error',
    DUAL_CLIENT_RPC_ERROR: 'Daemon rejected the requested operation',
    DUAL_CONTRACT_INVALID: 'Invalid authority contract parameters',
    DUAL_PATH_ESCAPE: 'Invalid repository path',
    DUAL_TRANSITION_INVALID: 'Current Dual session state does not allow this operation',
    DUAL_SETUP_REQUIRED: 'Typed setup has not completed successfully for the current manifest',
    DUAL_PLAN_INVALID: 'Plan artifact or task graph is invalid',
    DUAL_PLAN_HASH_MISMATCH: 'Plan hash does not match the current plan artifact',
    DUAL_PLAN_REVISION_MISMATCH: 'Plan revision does not match the active Dual session',
    DUAL_CAPABILITY_BLOCKED: 'Dual capability preflight is blocked',
    DUAL_SESSION_NOT_FOUND: 'Active Dual session was not found',
    DUAL_SESSION_BLOCKED: 'Dual session is blocked',
    DUAL_MCP_RESPONSE_TOO_LARGE: 'Tool response exceeds maximum size limit',
    DUAL_MCP_INVALID_DAEMON_RESPONSE: 'Daemon response was invalid or unacknowledged',
    DUAL_MCP_BEGIN_ERROR: 'Failed to begin Dual authority session',
    DUAL_MCP_REGISTER_PLAN_ERROR: 'Failed to register plan with Dual authority daemon',
    DUAL_MCP_STATUS_ERROR: 'Failed to get session status from Dual authority daemon',
    DUAL_MCP_COMPLETION_ERROR: 'Failed to evaluate completion with Dual authority daemon',
    DUAL_MCP_QUALITY_ERROR: 'Failed to execute a quality checkpoint with Dual authority daemon',
    DUAL_MCP_RESUME_ERROR: 'Failed to resume session with Dual authority daemon',
    DUAL_MCP_ERROR: 'An error occurred during tool execution',
};

// --------------------------------------------------------------------------
// Canonicalization & Path Validation Helpers
// --------------------------------------------------------------------------
function canonicalizeExistingDirectory(p) {
    if (!p || typeof p !== 'string' || p.trim().length === 0) {
        throw new DualDaemonClientError(
            'DUAL_WORKSPACE_ROOT_INVALID',
            'Workspace root must be an existing directory'
        );
    }
    let canonical;
    try {
        if (!fs.existsSync(p)) {
            throw new Error('Directory does not exist');
        }
        canonical = fs.realpathSync?.native
            ? fs.realpathSync.native(p)
            : (fs.realpathSync ? fs.realpathSync(p) : path.resolve(p));
    } catch {
        throw new DualDaemonClientError(
            'DUAL_WORKSPACE_ROOT_INVALID',
            'Workspace root must be an existing directory'
        );
    }

    try {
        const stat = fs.statSync(canonical);
        if (!stat.isDirectory()) {
            throw new DualDaemonClientError(
                'DUAL_WORKSPACE_ROOT_INVALID',
                'Workspace root must be an existing directory'
            );
        }
    } catch (err) {
        if (err instanceof DualDaemonClientError) throw err;
        throw new DualDaemonClientError(
            'DUAL_WORKSPACE_ROOT_INVALID',
            'Workspace root must be an existing directory'
        );
    }
    return canonical;
}

function assertWorkspaceMatches(inputWorkspaceRoot, boundRoot) {
    let canonicalInput;
    try {
        canonicalInput = canonicalizeExistingDirectory(inputWorkspaceRoot);
    } catch {
        throw new DualDaemonClientError(
            'DUAL_WORKSPACE_MISMATCH',
            'Workspace root does not match bound workspace'
        );
    }
    if (canonicalInput !== boundRoot) {
        throw new DualDaemonClientError(
            'DUAL_WORKSPACE_MISMATCH',
            'Workspace root does not match bound workspace'
        );
    }
}

export function isValidRepoRelativePath(candidate) {
    if (typeof candidate !== 'string' || candidate.length === 0 || candidate.length > 1024) {
        return false;
    }
    // Reject colons anywhere (drive letters, alternate data streams)
    if (candidate.includes(':')) {
        return false;
    }
    // Reject ASCII control characters (\x00-\x1f and \x7f)
    if (/[\x00-\x1f\x7f]/.test(candidate)) {
        return false;
    }
    // Reject backslashes and absolute/UNC paths
    if (candidate.includes('\\') || candidate.startsWith('/')) {
        return false;
    }
    const segments = candidate.split('/');
    for (const seg of segments) {
        if (seg === '' || seg === '.' || seg === '..') {
            return false;
        }
        // Reject trailing dot or trailing space segments
        if (seg.endsWith('.') || seg.endsWith(' ')) {
            return false;
        }
        // Reject Windows reserved device basenames (case-insensitive, with any extensions)
        if (/^(?:CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\..*)?$/i.test(seg)) {
            return false;
        }
    }
    return true;
}

// Task attempts have no fixed ceiling here: the authority's correction policy
// bounds them, and a user reopen starts a new series (omni-p8-test LANDING-4).
const TaskAttemptSchema = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);

const StrictRepoPathSchema = z.string()
    .min(1)
    .max(1024)
    .refine(isValidRepoRelativePath, {
        message: 'Invalid repository path: must be a normalized, repo-relative POSIX path without traversal, colons, control chars, reserved devices, or trailing dots/spaces',
    });

const RepoWorkingDirectorySchema = z.union([
    z.literal('.'),
    StrictRepoPathSchema,
]);

// --------------------------------------------------------------------------
// Tool Formatting Helpers
// --------------------------------------------------------------------------
function formatToolSuccess(data) {
    // The same data travels twice (text + structuredContent). A real project's
    // coverage gate (DemoOm, 2026-11-11) passed 16 KiB pretty-printed while
    // fitting compact, so degrade before refusing: pretty text + structured,
    // compact text + structured, then compact text alone (these tools declare
    // no outputSchema, so structuredContent is optional).
    const compact = JSON.stringify(data);
    const candidates = [
        { content: [{ type: 'text', text: JSON.stringify(data, null, 2) }], structuredContent: data },
        { content: [{ type: 'text', text: compact }], structuredContent: data },
        { content: [{ type: 'text', text: compact }] },
    ];
    for (const result of candidates) {
        if (Buffer.byteLength(JSON.stringify(result), 'utf8') <= MAX_SERIALIZED_BYTES) return result;
    }
    return formatToolError(
        'DUAL_MCP_RESPONSE_TOO_LARGE',
        'Tool response exceeds maximum size limit of 16 KiB'
    );
}

function formatToolError(code, customMessage, customDetails) {
    const safeCode = (typeof code === 'string' && /^[A-Z0-9_]{1,64}$/.test(code))
        ? code
        : 'DUAL_MCP_ERROR';
    const safeMessage = PUBLIC_ERROR_MESSAGES[safeCode] || (typeof customMessage === 'string' && !customMessage.includes('/') && !customMessage.includes('\\') ? customMessage.slice(0, 256) : 'An error occurred during tool execution');

    let safeDetails;
    if (customDetails && typeof customDetails === 'object') {
        safeDetails = {};
        for (const [k, v] of Object.entries(customDetails)) {
            if (typeof v === 'string' && !v.includes('/') && !v.includes('\\') && v.length <= 512) {
                safeDetails[k] = v;
            }
        }
        if (Object.keys(safeDetails).length === 0) {
            safeDetails = undefined;
        }
    }

    const errorPayload = {
        error: {
            code: safeCode,
            message: safeMessage,
            ...(safeDetails ? { details: safeDetails } : {}),
        },
    };
    const text = JSON.stringify(errorPayload, null, 2);
    return {
        isError: true,
        content: [{
            type: 'text',
            text,
        }],
        structuredContent: errorPayload,
    };
}

function handleToolError(err, fallbackCode) {
    const code = (err && typeof err.code === 'string' && PUBLIC_ERROR_MESSAGES[err.code])
        ? err.code
        : fallbackCode;
    let details;
    const rawMsg = err?.message || (typeof err?.details === 'string' ? err.details : err?.details?.message);
    if (typeof rawMsg === 'string' && !rawMsg.includes('/') && !rawMsg.includes('\\')) {
        const sanitized = rawMsg
            .replace(/bearer\s+[a-z0-9_-]+/gi, '[REDACTED_TOKEN]')
            .slice(0, 512);
        details = { reason: sanitized };
    }
    // A code without a public message is still a safe identifier: keep it, so a
    // masked failure (DUAL_QC_*, a correction refusal) stays diagnosable.
    if (code !== err?.code && typeof err?.code === 'string' && /^[A-Z][A-Z0-9_]{1,63}$/.test(err.code)) {
        details = { ...details, cause_code: err.code };
    }
    return formatToolError(code, undefined, details);
}

// --------------------------------------------------------------------------
// Session Health Pre-Check
// --------------------------------------------------------------------------
async function assertHealthySession(client, expectedSessionId, boundRoot) {
    const health = await client.health();
    if (!health || typeof health !== 'object' || health.status !== 'healthy') {
        throw new DualDaemonClientError(
            'DUAL_DAEMON_UNHEALTHY',
            'Dual authority daemon is unhealthy or not running'
        );
    }
    let healthCanonicalRoot;
    try {
        healthCanonicalRoot = canonicalizeExistingDirectory(health.workspace_root || '');
    } catch {
        throw new DualDaemonClientError(
            'DUAL_WORKSPACE_MISMATCH',
            'Daemon workspace root does not match bound workspace'
        );
    }
    if (healthCanonicalRoot !== boundRoot) {
        throw new DualDaemonClientError(
            'DUAL_WORKSPACE_MISMATCH',
            'Daemon workspace root does not match bound workspace'
        );
    }
    if (!health.session_id || health.session_id !== expectedSessionId) {
        throw new DualDaemonClientError(
            'DUAL_SESSION_MISMATCH',
            'Session ID does not match active daemon session'
        );
    }
    return health;
}

// --------------------------------------------------------------------------
// Status Result Deep Sanitizers (Strict Fail-Closed Authority Validation)
// --------------------------------------------------------------------------
function sanitizeStatusTasks(rawTasks, { leases = {}, sessionState } = {}) {
    if (rawTasks === undefined || rawTasks === null) {
        return { tasks: {}, tasks_truncated: false, tasks_total: 0 };
    }
    if (typeof rawTasks !== 'object' || Array.isArray(rawTasks)) {
        throw new DualDaemonClientError(
            'DUAL_MCP_INVALID_DAEMON_RESPONSE',
            'Invalid tasks container in status response'
        );
    }
    const entries = Object.entries(rawTasks);
    const total = entries.length;
    const truncated = total > MAX_STATUS_TASKS;
    const slice = entries.slice(0, MAX_STATUS_TASKS);
    const tasks = {};

    for (const [key, tInfo] of slice) {
        if (!tInfo || typeof tInfo !== 'object' || Array.isArray(tInfo)) {
            throw new DualDaemonClientError(
                'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                'Invalid task entry in status response'
            );
        }
        const rawTaskId = tInfo.task_id || key;
        if (
            typeof rawTaskId !== 'string' ||
            !TaskIdSchema.safeParse(rawTaskId).success ||
            (tInfo.task_id && key !== tInfo.task_id)
        ) {
            throw new DualDaemonClientError(
                'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                'Invalid task_id in status response'
            );
        }
        const taskId = rawTaskId;

        if (tInfo.owner !== 'codex' && tInfo.owner !== 'agy') {
            throw new DualDaemonClientError(
                'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                'Invalid task owner authority in status response'
            );
        }
        const owner = tInfo.owner;

        if (!TaskAuthorityStateSchema.safeParse(tInfo.state).success) {
            throw new DualDaemonClientError(
                'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                'Invalid task authority state in status response'
            );
        }
        const state = tInfo.state;

        const title = typeof tInfo.title === 'string' ? tInfo.title.slice(0, 128) : '';

        let allowed_files = [];
        if (tInfo.allowed_files !== undefined) {
            if (!Array.isArray(tInfo.allowed_files)) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Invalid allowed_files format in status response'
                );
            }
            for (const f of tInfo.allowed_files) {
                if (typeof f !== 'string' || !isValidRepoRelativePath(f)) {
                    throw new DualDaemonClientError(
                        'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                        'Invalid allowed_files path in status response'
                    );
                }
            }
            allowed_files = tInfo.allowed_files
                .slice(0, MAX_ALLOWED_FILES_PER_TASK)
                .map((f) => f.slice(0, 128));
        }

        tasks[taskId] = {
            task_id: taskId,
            state,
            owner,
            owner_role: ownerRole(owner),
            title,
            allowed_files,
        };
        // SPEC-SQUAD-P5 §6: the independent reviewer's verdict for the current attempt.
        if (tInfo.qcReview !== undefined) {
            const review = z.object({ attempt: z.number().int().min(1), status: z.enum(['running', 'completed', 'failed']),
                runtime: z.enum(['codex', 'agy', 'claude']), model: z.string().min(1).max(128),
                verdict: z.enum(['APPROVE', 'NEEDS_FIX', 'REJECT']).optional(), findings_count: z.number().int().min(0).optional(),
                code: z.string().regex(/^[A-Z][A-Z0-9_]{0,63}$/).optional() }).passthrough().safeParse(tInfo.qcReview);
            if (!review.success) throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid reviewer QC state');
            const { attempt, status: reviewStatus, runtime, model, verdict, findings_count: findingsCount, code } = review.data;
            tasks[taskId].qc_review = { attempt, status: reviewStatus, runtime, model,
                ...(verdict ? { verdict } : {}), ...(findingsCount !== undefined ? { findings_count: findingsCount } : {}), ...(code ? { code } : {}) };
        }
        if (tInfo.lastOutcome !== undefined) {
            const outcome = z.object({ attempt: TaskAttemptSchema,
                status: z.enum(['NEEDS_FIX', 'CONFLICT', 'FAILED']), code: z.string().regex(/^[A-Z0-9_]{1,128}$/),
                summary: z.string().min(1).max(2048) }).strict().safeParse(tInfo.lastOutcome);
            if (!outcome.success) throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid task outcome');
            tasks[taskId].last_outcome = { ...outcome.data, summary: outcome.data.summary.slice(0, 1024),
                ...(outcome.data.summary.length > 1024 ? { summary_truncated: true } : {}) };
        }
        if (tInfo.handoffRejection !== undefined) {
            const rejection = z.object({ request_id: TaskIdSchema, request_sha256: Sha256Schema,
                attempt: TaskAttemptSchema, binding_sha256: Sha256Schema,
                handoff_sha256: Sha256Schema, result_sha256: Sha256Schema,
                findings: TaskHandoffRejectionInputSchema.shape.findings }).strict().safeParse(tInfo.handoffRejection);
            if (!rejection.success || tInfo.lastOutcome?.status !== 'NEEDS_FIX'
                || tInfo.lastOutcome?.code !== 'DUAL_CONTROLLER_REVIEW_REJECTED'
                || tInfo.lastOutcome?.attempt !== rejection.data.attempt) {
                throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid controller rejection');
            }
            // Bound display while preserving the exact durable findings in the ledger.
            tasks[taskId].controller_findings = rejection.data.findings.slice(0, 8).map((finding) => ({
                ...finding, description: finding.description.slice(0, 512),
                ...(finding.description.length > 512 ? { description_truncated: true } : {}),
            }));
            if (rejection.data.findings.length > 8) tasks[taskId].findings_truncated = true;
        }
        if (tInfo.messages !== undefined) {
            const messageSchema = z.object({ message_id: TaskIdSchema, kind: z.enum(['question', 'reply']),
                body: z.string().min(1).max(4096), reply_to: TaskIdSchema.optional(),
                plan_revision: z.number().int().positive() }).strict();
            const parsed = z.array(messageSchema).max(100).safeParse(tInfo.messages);
            if (!parsed.success) throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid task messages');
            const pending = parsed.data.filter((message) => message.kind === 'question'
                && !parsed.data.some((reply) => reply.reply_to === message.message_id));
            tasks[taskId].pending_questions = pending.slice(0, 5).map((message) => ({
                message_id: message.message_id, body: message.body.slice(0, 1024),
                ...(message.body.length > 1024 ? { body_truncated: true } : {}),
            }));
            if (pending.length > 5) tasks[taskId].questions_truncated = true;
        }
        // O2: the typed next step, from the same derivation as `omni dual status`.
        // The rejection branch above already validated handoffRejection.attempt.
        tasks[taskId].next_action = authorityNextAction(tInfo, sessionState,
            deriveAuthorityTaskState({ ...tInfo, task_id: taskId }, leases));
    }

    return { tasks, tasks_truncated: truncated, tasks_total: total };
}

function sanitizeStatusGates(rawGates) {
    if (rawGates === undefined || rawGates === null) {
        return { gates: {}, gates_truncated: false, gates_total: 0 };
    }
    if (typeof rawGates !== 'object' || Array.isArray(rawGates)) {
        throw new DualDaemonClientError(
            'DUAL_MCP_INVALID_DAEMON_RESPONSE',
            'Invalid gates container in status response'
        );
    }
    const entries = Object.entries(rawGates);
    const total = entries.length;
    const truncated = total > MAX_STATUS_GATES;
    const slice = entries.slice(0, MAX_STATUS_GATES);
    const gates = {};

    for (const [gateKey, gInfo] of slice) {
        if (!gInfo || typeof gInfo !== 'object' || Array.isArray(gInfo)) {
            throw new DualDaemonClientError(
                'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                'Invalid gate entry in status response'
            );
        }
        const rawGateId = gInfo.gate_id || gateKey;
        if (
            typeof rawGateId !== 'string' ||
            rawGateId.length === 0 ||
            rawGateId.length > 64 ||
            !/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.test(rawGateId) ||
            (gInfo.gate_id && gateKey !== gInfo.gate_id)
        ) {
            throw new DualDaemonClientError(
                'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                'Invalid gate_id in status response'
            );
        }
        const gateId = rawGateId;

        if (!GateStatusSchema.safeParse(gInfo.status).success) {
            throw new DualDaemonClientError(
                'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                'Invalid gate status authority in status response'
            );
        }
        const status = gInfo.status;

        let required;
        if (gInfo.required !== undefined) {
            if (typeof gInfo.required !== 'boolean') {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Invalid gate required field in status response'
                );
            }
            required = gInfo.required;
        }

        let reason;
        if (gInfo.reason !== undefined) {
            if (typeof gInfo.reason !== 'string') {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Invalid gate reason in status response'
                );
            }
            reason = gInfo.reason.slice(0, 128);
        }

        let evidence_sha256;
        if (gInfo.evidence_sha256 !== undefined) {
            if (typeof gInfo.evidence_sha256 !== 'string' || !/^[0-9a-f]{64}$/.test(gInfo.evidence_sha256)) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Invalid gate evidence_sha256 in status response'
                );
            }
            evidence_sha256 = gInfo.evidence_sha256;
        }

        gates[gateId] = {
            gate_id: gateId,
            status,
            ...(required !== undefined ? { required } : {}),
            ...(reason !== undefined ? { reason } : {}),
            ...(evidence_sha256 !== undefined ? { evidence_sha256 } : {}),
        };
    }
    return { gates, gates_truncated: truncated, gates_total: total };
}

// A gate waiting for the person (SPEC-SQUAD-P3 §5.3). Reported so the
// orchestrator can relay it; approving is not something this server can do.
const AwaitingGateSchema = z.object({
    gate_id: ApprovalGateIdSchema, phase: ApprovalPhaseSchema, task_id: TaskIdSchema.optional(),
    summary: z.string().min(1).max(512), digest: Sha256Schema, how: z.string().min(1).max(256),
}).strict();

const IntegrateGateSchema = z.object({
    gate_id: ApprovalGateIdSchema, digest: Sha256Schema, summary: z.string().min(1).max(512),
    how: z.string().min(1).max(256).optional(), reason: z.string().min(1).max(1024).optional(),
}).strict();

function sanitizeAwaitingGate(rawGate) {
    if (rawGate === undefined || rawGate === null) return null;
    const parsed = AwaitingGateSchema.safeParse(rawGate);
    if (!parsed.success) {
        throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid awaiting_gate in status response');
    }
    return parsed.data;
}

function sanitizeStatusBlocked(rawBlocked) {
    if (rawBlocked === false || rawBlocked === undefined || rawBlocked === null) {
        return false;
    }
    if (rawBlocked === true) {
        return true;
    }
    if (typeof rawBlocked === 'object' && !Array.isArray(rawBlocked)) {
        const rawCode = rawBlocked.code ?? rawBlocked.blocker_code ?? rawBlocked.blockerCode;
        const rawReason = rawBlocked.reason;
        if (
            typeof rawCode !== 'string' ||
            rawCode.length === 0 ||
            rawCode.length > 64 ||
            typeof rawReason !== 'string' ||
            rawReason.length === 0 ||
            rawReason.length > 256
        ) {
            throw new DualDaemonClientError(
                'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                'Invalid blocked object in status response'
            );
        }
        return {
            code: rawCode.slice(0, 64),
            reason: rawReason.slice(0, 128),
        };
    }
    throw new DualDaemonClientError(
        'DUAL_MCP_INVALID_DAEMON_RESPONSE',
        'Invalid blocked format in status response'
    );
}

function sanitizeStatusIntegrity(rawIntegrity) {
    if (rawIntegrity === undefined || rawIntegrity === null) {
        return undefined;
    }
    if (typeof rawIntegrity !== 'object' || Array.isArray(rawIntegrity)) {
        throw new DualDaemonClientError(
            'DUAL_MCP_INVALID_DAEMON_RESPONSE',
            'Invalid integrity format in status response'
        );
    }
    if (typeof rawIntegrity.valid !== 'boolean') {
        throw new DualDaemonClientError(
            'DUAL_MCP_INVALID_DAEMON_RESPONSE',
            'Invalid or missing integrity valid boolean in status response'
        );
    }
    const rawEventCount = rawIntegrity.event_count !== undefined
        ? rawIntegrity.event_count
        : rawIntegrity.eventCount;
    if (
        typeof rawEventCount !== 'number' ||
        !Number.isInteger(rawEventCount) ||
        rawEventCount < 0 ||
        rawEventCount > Number.MAX_SAFE_INTEGER
    ) {
        throw new DualDaemonClientError(
            'DUAL_MCP_INVALID_DAEMON_RESPONSE',
            'Invalid or missing integrity event count in status response'
        );
    }
    return {
        valid: rawIntegrity.valid,
        event_count: rawEventCount,
    };
}

// --------------------------------------------------------------------------
// Completion Blockers Sanitizer (Redacts Hashes & Tokens, Never String(obj))
// --------------------------------------------------------------------------
function sanitizeCompletionBlockers(rawBlockers) {
    if (rawBlockers === undefined || rawBlockers === null) {
        return { blockers: [], blockers_truncated: false, blockers_total: 0 };
    }
    if (!Array.isArray(rawBlockers)) {
        throw new DualDaemonClientError(
            'DUAL_MCP_INVALID_DAEMON_RESPONSE',
            'Blockers must be an array in completion response'
        );
    }
    const total = rawBlockers.length;
    const truncated = total > MAX_COMPLETION_BLOCKERS;
    const slice = rawBlockers.slice(0, MAX_COMPLETION_BLOCKERS);
    const blockers = [];

    for (const item of slice) {
        if (typeof item !== 'string') {
            throw new DualDaemonClientError(
                'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                'Blocker element must be a string'
            );
        }
        // 1. Remove ASCII control characters
        let cleaned = item.replace(/[\x00-\x1f\x7f]/g, '');

        // 2. Redact standalone 64-hex and 40-hex hashes
        cleaned = cleaned.replace(/\b[0-9a-fA-F]{64}\b/g, '[REDACTED_HASH]');
        cleaned = cleaned.replace(/\b[0-9a-fA-F]{40}\b/g, '[REDACTED_HASH]');

        // 3. Redact bearer tokens and sensitive keys
        cleaned = cleaned.replace(/(?:bearer\s+|token[:=]\s*)[A-Za-z0-9._~+/-]{16,}/gi, 'bearer [REDACTED_TOKEN]');
        cleaned = cleaned.replace(/\b(?:omni|dual|tok|sec|key)_[A-Za-z0-9_-]{16,}\b/gi, '[REDACTED_TOKEN]');

        // 4. Bound length
        cleaned = cleaned.slice(0, MAX_BLOCKER_LENGTH).trim();
        blockers.push(cleaned);
    }

    return { blockers, blockers_truncated: truncated, blockers_total: total };
}

// --------------------------------------------------------------------------
// Tool Input Schemas (Strict, Bounded Zod Schemas)
// --------------------------------------------------------------------------
const BeginInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    expected_baseline: BaselineIdentitySchema.optional(),
    session_id: z.string().min(1).max(128).optional(),
    mode: z.literal('auto').default('auto'),
}).strict();

const RegisterPlanInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
    plan_revision: z.number().int().positive().max(100000),
    plan_path: StrictRepoPathSchema,
    plan_sha256: Sha256Schema,
    acceptance_policy: AcceptancePolicySchema.optional(),
    tasks: z.array(z.object({
        task_id: TaskIdSchema,
        title: z.string().min(1).max(256),
        // Role names (worker | orchestrator) or legacy slot ids (agy | codex).
        owner: PlanOwnerSchema.optional(),
        allowed_files: z.array(StrictRepoPathSchema).max(100),
        goal: z.string().min(1).max(1024).optional(),
        category: z.string().min(1).max(128).optional(),
        complexity: z.string().min(1).max(128).optional(),
        risk: z.string().min(1).max(128).optional(),
        deny_patterns: z.array(z.string().min(1).max(256)).max(100).optional(),
        validation_commands: z.array(z.object({
            program: z.string().min(1).max(256),
            args: z.array(z.string().max(256)).max(100),
            cwd: RepoWorkingDirectorySchema,
        }).strict()).max(50).optional(),
        context_files: z.array(StrictRepoPathSchema).max(100).optional(),
        // JSON-schema transport shape; daemon validates exact bounded input and task ownership.
        external_operations: z.array(z.object({
            tool_name: z.string().regex(/^mcp__stitch__[a-z][a-z0-9_]{0,95}$/),
            tool_input: z.record(z.string(), z.unknown()),
            evidence_file: StrictRepoPathSchema,
        }).strict()).max(20).optional(),
        execution_mode: z.enum(['shared', 'isolated']).optional(),
        dependency_mode: z.enum(['none', 'npm-ci']).optional(),
        depends_on: z.array(TaskIdSchema).max(100).optional(),
    }).strict()).min(1).max(500),
}).strict();

const StatusInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
}).strict();

const QualityInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
    cycle_index: z.union([z.literal(1), z.literal(2), z.literal(3)]),
}).strict();

const AcceptanceCheckIdSchema = ReviewSubmissionSchema.shape.check_results.element.shape.check_id;
const MissingReviewCheckIdsSchema = z.array(AcceptanceCheckIdSchema).min(1).max(MAX_ACCEPTANCE_CHECKS)
    .refine((checkIds) => new Set(checkIds).size === checkIds.length, 'missing check IDs must be unique');
const QualityExecuteResponseSchema = z.object({ quality_evidence: QualityEvidenceSchema }).strict();

const QcCommandOutputSchema = z.object({
    command: z.string().min(1).max(256),
    exit_code: z.number().int(),
    duration_ms: z.number().int().min(0),
    output: z.string().max(16384).optional(),
}).strict();

const QcEvidenceSchema = z.object({
    task_id: TaskIdSchema,
    verdict: z.literal('SUCCESS'),
    plan_revision: z.number().int().positive().max(100000),
    diff_fingerprint: Sha256Schema,
    command_outputs: z.array(QcCommandOutputSchema).min(1).max(50),
    findings: z.array(z.string().max(256)).max(0),
    modified_files: z.array(StrictRepoPathSchema),
}).strict();

const CompletionInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
    isolated_qc: z.object({ task_id: TaskIdSchema, plan_revision: z.number().int().positive().max(100000) }).strict().optional(),
    qc_evidence: QcEvidenceSchema.optional(),
    ui_evidence: UiEvidenceSchema.optional(),
    // F17: the daemon measures the UI once with its own browser runner.
    ui_measure: z.literal(true).optional(),
}).strict();

const CorrectionStartInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
    task_id: TaskIdSchema,
    reason: z.string().min(1).max(2048),
    expected_sequence: z.number().int().nonnegative(),
    start_fingerprint: Sha256Schema,
    failure_check_id: z.string().min(1).max(128),
}).strict();

const AcceptanceReviewPrepareInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
    task_id: TaskIdSchema,
    plan_revision: z.number().int().positive().max(100000),
}).strict();

const AcceptanceReviewSubmitInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
    task_id: TaskIdSchema,
    plan_revision: z.number().int().positive().max(100000),
    review_submission: ReviewSubmissionSchema,
}).strict();

const CorrectionCompleteInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
    correction_id: z.string().uuid(),
    summary: z.string().min(1).max(2048).optional(),
}).strict();

const SessionBlockInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
    reason: z.string().min(1).max(2048),
    blocker_code: z.string().min(1).max(128),
}).strict();

const InboxInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
}).strict();

const ResumeInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    session_id: z.string().min(1).max(128),
    recovery: z.object({ task_id: TaskIdSchema, plan_revision: z.number().int().positive().max(100000) }).strict().optional(),
    context_reply: z.object({ task_id: TaskIdSchema, plan_revision: z.number().int().positive().max(100000),
        message_id: TaskIdSchema, reply_to: TaskIdSchema, body: z.string().min(1).max(4096).refine((body) => body.trim().length > 0) }).strict().optional(),
    correction: z.object({ task_id: TaskIdSchema, plan_revision: z.number().int().positive().max(100000),
        request_id: TaskIdSchema, expected_attempt: TaskAttemptSchema,
        reason: z.string().min(1).max(2048).refine((body) => body.trim().length > 0) }).strict().optional(),
}).strict();

const RejectHandoffInputSchema = z.object({
    workspace_root: z.string().min(1).max(1024),
    ...TaskHandoffRejectionInputSchema.shape,
}).strict().refine(({ workspace_root, ...submission }) => TaskHandoffRejectionInputSchema.safeParse(submission).success,
    'Invalid bounded rejection submission');
const RejectHandoffResponseSchema = z.object({ acknowledged: z.literal(true), reused: z.boolean(), task_id: TaskIdSchema,
    attempt: TaskAttemptSchema, status: z.literal('NEEDS_FIX') }).strict();

// Exported for machine validation of the public workflow template. Runtime
// handlers and documentation tests consume these exact production schemas.
export {
    BeginInputSchema,
    RegisterPlanInputSchema,
    QualityInputSchema,
    CompletionInputSchema,
    CorrectionStartInputSchema,
    AcceptanceReviewPrepareInputSchema,
    AcceptanceReviewSubmitInputSchema,
    CorrectionCompleteInputSchema,
    SessionBlockInputSchema,
    InboxInputSchema,
    ResumeInputSchema,
    RejectHandoffInputSchema,
};

// --------------------------------------------------------------------------
// Factory Function
// --------------------------------------------------------------------------
export function createOmniDualMcpServer(options = {}) {
    const rawWorkspaceRoot = options.workspaceRoot || process.cwd();
    const boundRoot = canonicalizeExistingDirectory(rawWorkspaceRoot);

    const clientFactory = options.createClient || ((clientOpts) => createDaemonClient(clientOpts));

    function getClient() {
        return clientFactory({
            workspaceRoot: boundRoot,
            timeoutMs: MCP_REQUEST_TIMEOUT_MS,
        });
    }

    const server = new McpServer({
        name: 'omni-dual-mcp-server',
        version: '3.0.0',
    });

    server.registerTool('omni_dual_coverage_inspect', {
        description: 'Inspect all decision dimensions, proposals, exclusions and the blocking coverage gate',
        inputSchema: z.object({ workspace_root: z.string(), session_id: z.string().min(1) }).strict(),
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const gate = await client.request('coverage.inspect', { session_id: args.session_id });
            const status = await client.status(args.session_id);
            // The full gate (plan copy, file paths) is what the terminal table
            // shows; sent twice by MCP it exceeded the 16 KiB bound on a real
            // run. The orchestrator gets the decisions plus the exact fields
            // omni_dual_coverage_approve must echo.
            const { plan: _plan, artifact_path: _artifactPath, report_path: _reportPath, receipt, ...compact } = gate && typeof gate === 'object' ? gate : {};
            // The receipt's approved artifact repeats the whole table (~16 KB in omni-p8-test);
            // which approval it is matters, not a second copy of it.
            const receiptSummary = receipt && typeof receipt === 'object' ? { request_id: receipt.request_id, session_id: receipt.session_id,
                plan_revision: receipt.plan_revision, task_ids: receipt.task_ids } : undefined;
            return formatToolSuccess({ ...compact, ...(receiptSummary ? { receipt: receiptSummary } : {}), approve_with: {
                session_id: args.session_id, workspace: status?.workspace_id,
                plan_revision: status?.plan_revision, candidate_digest: gate?.candidate_digest } });
        } catch (error) { return handleToolError(error, 'DUAL_MCP_ERROR'); }
    });
    server.registerTool('omni_dual_coverage_approve', {
        description: 'Approve explicit dimension IDs from a user instruction; never self-approve worker assumptions. Copy session_id, workspace (the workspace_id, not a path), plan_revision and candidate_digest from inspect approve_with.',
        inputSchema: z.object({ workspace_root: z.string(), submission: z.object({
            request_id: z.string().min(1), session_id: z.string().min(1), workspace: z.string().min(1),
            plan_revision: z.number().int().positive(), candidate_digest: Sha256Schema,
            actor: z.string().min(1), source: z.string().min(1),
            decisions: z.array(z.object({ id: z.string().min(1), state: z.enum(['pinned', 'delegated', 'not_applicable']),
                value: z.unknown().optional(), constraints: z.array(z.union([z.string(), z.record(z.string(), z.unknown())])).optional(),
                reason: z.string().optional() }).strict()),
        }).strict() }).strict(),
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.submission.session_id, boundRoot);
            return formatToolSuccess(await client.request('coverage.approve', args.submission));
        } catch (error) { return handleToolError(error, 'DUAL_MCP_ERROR'); }
    });

    // 1. omni_dual_begin
    server.registerTool('omni_dual_begin', {
        description: 'Begin a new Dual AUTO authority session or attach to matching existing session',
        inputSchema: BeginInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            const result = await client.beginSession({
                workspace_root: boundRoot,
                expected_baseline: args.expected_baseline,
                session_id: args.session_id,
                mode: args.mode || 'auto',
            });
            if (
                !result ||
                typeof result !== 'object' ||
                typeof result.session_id !== 'string' ||
                result.session_id.length === 0 ||
                result.session_id.length > 128 ||
                (args.session_id && result.session_id !== args.session_id) ||
                !SessionStateSchema.safeParse(result.state).success ||
                typeof result.workspace_id !== 'string' ||
                result.workspace_id.length === 0 ||
                result.workspace_id.length > 128 ||
                typeof result.workspace_root !== 'string' ||
                result.workspace_root.length === 0 ||
                !result.expected_baseline ||
                typeof result.expected_baseline !== 'object' ||
                !BaselineIdentitySchema.safeParse(result.expected_baseline).success ||
                (args.expected_baseline && (result.expected_baseline.kind !== args.expected_baseline.kind || result.expected_baseline.id !== args.expected_baseline.id)) ||
                typeof result.plan_revision !== 'number' ||
                !Number.isInteger(result.plan_revision) ||
                result.plan_revision <= 0 ||
                result.plan_revision > 100000
            ) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned an invalid or incomplete begin session response'
                );
            }

            let resultCanonicalRoot;
            try {
                resultCanonicalRoot = canonicalizeExistingDirectory(result.workspace_root);
            } catch {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned an invalid workspace root in begin session'
                );
            }
            if (resultCanonicalRoot !== boundRoot) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned workspace root that does not match bound root'
                );
            }

            return formatToolSuccess({
                session_id: result.session_id,
                state: result.state,
                workspace_id: result.workspace_id,
                workspace_root: result.workspace_root,
                expected_baseline: {
                    kind: result.expected_baseline.kind,
                    id: result.expected_baseline.id,
                },
                plan_revision: result.plan_revision,
            });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_BEGIN_ERROR');
        }
    });

    // 2. omni_dual_register_plan
    server.registerTool('omni_dual_register_plan', {
        description: 'Register an approved implementation plan and task graph with the Dual authority daemon',
        inputSchema: RegisterPlanInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const result = await client.request('plan.register', {
                session_id: args.session_id,
                plan_revision: args.plan_revision,
                plan_path: args.plan_path,
                plan_sha256: args.plan_sha256,
                ...(args.acceptance_policy ? { acceptance_policy: args.acceptance_policy } : {}),
                tasks: args.tasks,
            }, { timeoutMs: MCP_PLAN_REGISTER_TIMEOUT_MS });
            if (
                !result ||
                typeof result !== 'object' ||
                result.session_id !== args.session_id ||
                result.plan_revision !== args.plan_revision ||
                !['PLANNED', 'EXECUTING'].includes(result.state) ||
                result.registered !== true ||
                typeof result.total_tasks !== 'number' ||
                result.total_tasks < 1
            ) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned an invalid or unacknowledged register plan response'
                );
            }
            return formatToolSuccess({
                session_id: result.session_id,
                state: result.state,
                plan_revision: result.plan_revision,
                total_tasks: result.total_tasks,
                registered: true,
            });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_REGISTER_PLAN_ERROR');
        }
    });

    // 3. omni_dual_status
    server.registerTool('omni_dual_status', {
        // Tool names stay omni_dual_* so generated Codex configs keep working (SPEC-SQUAD-P3 §6).
        description: 'Query current Dual session authority state, tasks, gates, awaiting human gate, and ledger integrity (same session as `omni squad status`). Follow `next` (and each task\'s next_action); relay a gate to the person, never approve it',
        inputSchema: StatusInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const result = await client.status(args.session_id);

            if (
                !result ||
                typeof result !== 'object' ||
                typeof result.session_id !== 'string' ||
                result.session_id !== args.session_id ||
                !SessionStateSchema.safeParse(result.state).success ||
                typeof result.workspace_id !== 'string' ||
                result.workspace_id.length === 0 ||
                result.workspace_id.length > 128 ||
                typeof result.workspace_root !== 'string' ||
                result.workspace_root.length === 0 ||
                typeof result.plan_revision !== 'number' ||
                !Number.isInteger(result.plan_revision) ||
                result.plan_revision <= 0 ||
                result.plan_revision > 100000 ||
                !result.current_baseline ||
                typeof result.current_baseline !== 'object' ||
                !BaselineIdentitySchema.safeParse(result.current_baseline).success
            ) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned an invalid status response'
                );
            }

            let statusCanonicalRoot;
            try {
                statusCanonicalRoot = canonicalizeExistingDirectory(result.workspace_root);
            } catch {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned an invalid workspace root in status response'
                );
            }
            if (statusCanonicalRoot !== boundRoot) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned workspace root that does not match bound root'
                );
            }

            const { tasks, tasks_truncated, tasks_total } = sanitizeStatusTasks(result.tasks, {
                leases: result.leases && typeof result.leases === 'object' && !Array.isArray(result.leases) ? result.leases : {},
                sessionState: result.state,
            });
            const { gates, gates_truncated, gates_total } = sanitizeStatusGates(result.gates);
            const blocked = sanitizeStatusBlocked(result.blocked);
            const integrity = sanitizeStatusIntegrity(result.integrity);
            const awaitingGate = sanitizeAwaitingGate(result.awaiting_gate);

            const statusData = {
                session_id: result.session_id,
                workspace_id: result.workspace_id,
                workspace_root: result.workspace_root,
                state: result.state,
                plan_revision: result.plan_revision,
                current_baseline: {
                    kind: result.current_baseline.kind,
                    id: result.current_baseline.id,
                },
                tasks,
                ...(tasks_truncated ? { tasks_truncated: true, tasks_total } : {}),
                gates,
                ...(gates_truncated ? { gates_truncated: true, gates_total } : {}),
                blocked,
                ...(awaitingGate ? { awaiting_gate: awaitingGate } : {}),
                ...(integrity ? { integrity } : {}),
                // O2: follow this instead of inventing a recovery path.
                next: sessionNextAction({ state: result.state, blocked, awaitingGate,
                    taskActions: Object.fromEntries(Object.values(tasks).map((task) => [task.task_id, task.next_action])) }),
            };

            return formatToolSuccess(statusData);
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_STATUS_ERROR');
        }
    });

    // 4. omni_dual_quality
    server.registerTool('omni_dual_quality', {
        description: 'Execute and record one daemon-owned Dual quality checkpoint for the current session and source generation',
        inputSchema: QualityInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const result = await client.executeQualityCycle(args.session_id, args.cycle_index);
            const parsed = QualityExecuteResponseSchema.safeParse(result);
            if (!parsed.success || parsed.data.quality_evidence.cycle_index !== args.cycle_index) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned invalid quality evidence for the requested cycle'
                );
            }
            // F18a: record the cycle the way `omni dual qc` does. Executing it alone
            // left completion reporting the cycle missing (omni-p8-test f2522f66).
            const recorded = await client.evaluateCompletion(args.session_id, { quality_evidence: parsed.data.quality_evidence });
            // QualityEvidenceSchema deliberately carries no session/workspace IDs;
            // those identities are bound by the healthy client request and daemon RPC.
            return formatToolSuccess({
                session_id: args.session_id,
                quality_evidence: parsed.data.quality_evidence,
                recorded: true,
                ...(Array.isArray(recorded?.blockers) ? { blockers: recorded.blockers } : {}),
            });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_QUALITY_ERROR');
        }
    });

    // 5. omni_dual_completion
    server.registerTool('omni_dual_completion', {
        description: 'Evaluate Dual session completion readiness, verified gates, and completion receipt. For a UI gate pass ui_measure: true so the daemon measures the page itself; never build ui_evidence by hand. Follow next_action',
        inputSchema: CompletionInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            if (args.isolated_qc) {
                if (args.qc_evidence || args.ui_evidence) {
                    throw new DualDaemonClientError('DUAL_MCP_INVALID_INPUT', 'Isolated QC is a separate controller operation');
                }
                const result = await client.completeIsolatedTask(
                    args.session_id,
                    args.isolated_qc.task_id,
                    args.isolated_qc.plan_revision
                );
                if (result?.session_id !== args.session_id || result.verified !== false
                    || !SessionStateSchema.safeParse(result.session_state).success
                    || !['TASK_VERIFIED', 'NEEDS_FIX', 'CONFLICT', 'WAITING_FOR_LEASE', 'WAITING_FOR_INTEGRATION',
                        'WAITING_FOR_DEPENDENCY', 'WAITING_FOR_SCOPE', 'NEEDS_REVIEW',
                        'AWAITING_HUMAN_APPROVAL', 'INTEGRATION_REJECTED'].includes(result.status)) {
                    throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid isolated QC response');
                }
                let reviewDetails;
                if (result.status === 'NEEDS_REVIEW') {
                    const missing = MissingReviewCheckIdsSchema.safeParse(result.missing);
                    if (!missing.success) {
                        throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid isolated QC review check IDs');
                    }
                    const boundedMissing = missing.data.slice(0, MAX_MISSING_REVIEW_CHECKS);
                    reviewDetails = {
                        missing: boundedMissing,
                        ...(missing.data.length > MAX_MISSING_REVIEW_CHECKS
                            ? { missing_truncated: true, missing_total: missing.data.length }
                            : {}),
                    };
                }
                // Integration waits for the person; relay the gate, never approve it here.
                if (['AWAITING_HUMAN_APPROVAL', 'INTEGRATION_REJECTED'].includes(result.status)) {
                    const gate = IntegrateGateSchema.safeParse(result.gate);
                    if (!gate.success) throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid isolated QC gate');
                    reviewDetails = { gate: gate.data };
                }
                return formatToolSuccess({ verified: false, session_state: result.session_state,
                    isolated_task: { task_id: args.isolated_qc.task_id, status: result.status, ...reviewDetails },
                    next_action: ISOLATED_QC_ACTIONS[result.status] });
            }
            const result = await client.evaluateCompletion(args.session_id, {
                ...(args.qc_evidence ? { qc_evidence: args.qc_evidence } : {}),
                ...(args.ui_evidence ? { ui_evidence: args.ui_evidence } : {}),
                ...(args.ui_measure === true && !args.ui_evidence ? { ui_measure: true } : {}),
            });
            if (
                !result ||
                typeof result !== 'object' ||
                typeof result.verified !== 'boolean' ||
                !SessionStateSchema.safeParse(result.session_state).success
            ) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned an invalid completion evaluation response'
                );
            }
            const { blockers, blockers_truncated, blockers_total } = sanitizeCompletionBlockers(result.blockers);
            const receipt = (result.receipt && typeof result.receipt === 'object' && typeof result.receipt.receipt_sha256 === 'string' && /^[0-9a-f]{64}$/.test(result.receipt.receipt_sha256))
                ? { receipt_sha256: result.receipt.receipt_sha256 }
                : undefined;

            return formatToolSuccess({
                verified: result.verified,
                session_state: result.session_state,
                blockers,
                ...(blockers_truncated ? { blockers_truncated: true, blockers_total } : {}),
                ...(receipt ? { receipt } : {}),
                next_action: completionNextAction({ verified: result.verified, blockers }),
            });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_COMPLETION_ERROR');
        }
    });

    server.registerTool('omni_dual_reject_handoff', {
        description: 'Reject the current released isolated handoff with bounded controller findings before integration; never assigns PASS',
        inputSchema: RejectHandoffInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const { workspace_root, ...submission } = args;
            const parsed = TaskHandoffRejectionInputSchema.safeParse(submission);
            if (!parsed.success) throw new DualDaemonClientError('DUAL_CONTRACT_INVALID', 'Invalid handoff rejection');
            const client = getClient();
            await assertHealthySession(client, parsed.data.session_id, boundRoot);
            const result = RejectHandoffResponseSchema.safeParse(await client.rejectTaskHandoff(parsed.data));
            if (!result.success || result.data.task_id !== parsed.data.task_id || result.data.attempt !== parsed.data.expected_attempt) {
                throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid handoff rejection acknowledgement');
            }
            return formatToolSuccess(result.data);
        } catch (err) { return handleToolError(err, 'DUAL_MCP_ERROR'); }
    });

    // 6. omni_dual_resume
    server.registerTool('omni_dual_resume', {
        description: 'Resume an interrupted or paused Dual session from the last durable authority event',
        inputSchema: ResumeInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            if ([args.correction, args.context_reply, args.recovery].filter(Boolean).length > 1) throw new DualDaemonClientError('DUAL_MCP_INVALID_INPUT', 'Reply, correction and recovery are separate controller operations');
            if (args.recovery) {
                const recovered = await client.recoverTask(args.session_id, args.recovery.task_id, args.recovery.plan_revision);
                if (recovered?.taskId !== args.recovery.task_id || !['RECOVERED', 'NO_RECOVERY_NEEDED', 'WAITING_FOR_PROCESS',
                    'NEEDS_PROCESS_EVIDENCE', 'NEEDS_PROCESS_TREE_EVIDENCE'].includes(recovered.status)) {
                    throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid process recovery acknowledgment');
                }
                if (!['RECOVERED', 'NO_RECOVERY_NEEDED'].includes(recovered.status)) {
                    return formatToolSuccess({ session_id: args.session_id, resumed: false,
                        recovery: { task_id: args.recovery.task_id, status: recovered.status } });
                }
            }
            if (args.correction) {
                const acknowledgment = await client.correctTask(args.session_id, args.correction);
                if (acknowledgment?.acknowledged !== true || acknowledgment.attempt !== args.correction.expected_attempt + 1) {
                    throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Correction was not acknowledged');
                }
            }
            if (args.context_reply) {
                const acknowledgment = await client.replyToTask(args.session_id, args.context_reply);
                if (acknowledgment?.acknowledged !== true || acknowledgment.message_id !== args.context_reply.message_id) {
                    throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Controller reply was not acknowledged');
                }
            }
            const result = await client.request('session.resume', {
                session_id: args.session_id,
                ...(args.context_reply ? { task_id: args.context_reply.task_id, plan_revision: args.context_reply.plan_revision } : {}),
                ...(args.correction ? { task_id: args.correction.task_id, plan_revision: args.correction.plan_revision } : {}),
                ...(args.recovery ? { task_id: args.recovery.task_id, plan_revision: args.recovery.plan_revision } : {}),
            });
            if (result?.code === 'SPEC_COVERAGE_REQUIRED' && result.resumed === false) return formatToolSuccess(result);
            if (
                !result ||
                typeof result !== 'object' ||
                result.session_id !== args.session_id ||
                !SessionStateSchema.safeParse(result.state).success ||
                result.resumed !== true
            ) {
                throw new DualDaemonClientError(
                    'DUAL_MCP_INVALID_DAEMON_RESPONSE',
                    'Daemon returned an invalid or unacknowledged resume response'
                );
            }
            return formatToolSuccess({
                session_id: result.session_id,
                state: result.state,
                resumed: true,
            });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_RESUME_ERROR');
        }
    });

    server.registerTool('omni_dual_acceptance_correction_start', {
        description: 'Start a policy-bound acceptance correction with CAS sequence, failure provenance, and exact file scope',
        inputSchema: CorrectionStartInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const result = await client.startAcceptanceCorrection(args.session_id, {
                task_id: args.task_id,
                reason: args.reason,
                expected_sequence: args.expected_sequence,
                start_fingerprint: args.start_fingerprint,
                failure_check_id: args.failure_check_id,
            });
            if (!result || result.started !== true || result.session_id !== args.session_id
                || result.task_id !== args.task_id || typeof result.correction_id !== 'string') {
                throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid correction start response');
            }
            return formatToolSuccess({ session_id: args.session_id, ...result });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_ERROR');
        }
    });

    server.registerTool('omni_dual_acceptance_review_prepare', {
        description: 'Prepare a single-use daemon-bound acceptance review execution for the current candidate',
        inputSchema: AcceptanceReviewPrepareInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const result = await client.prepareAcceptanceReview(args.session_id, args.task_id, args.plan_revision);
            if (!ReviewExecutionSchema.safeParse(result).success
                || result.session_id !== args.session_id || result.task_id !== args.task_id
                || result.plan_revision !== args.plan_revision) {
                throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid acceptance review preparation response');
            }
            return formatToolSuccess(result);
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_ERROR');
        }
    });

    server.registerTool('omni_dual_acceptance_review_submit', {
        description: 'Submit untrusted review findings for daemon-owned attestation against a prepared execution',
        inputSchema: AcceptanceReviewSubmitInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const result = await client.submitAcceptanceReview(
                args.session_id,
                args.task_id,
                args.plan_revision,
                args.review_submission
            );
            if (!result || result.task_id !== args.task_id
                || !['PASSED', 'NEEDS_FIX', 'NEEDS_REVIEW'].includes(result.status)) {
                throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid acceptance review response');
            }
            return formatToolSuccess({ session_id: args.session_id, ...result });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_ERROR');
        }
    });

    server.registerTool('omni_dual_acceptance_correction_complete', {
        description: 'Complete a registered acceptance correction; validator status and delta scope are derived by the daemon',
        inputSchema: CorrectionCompleteInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const result = await client.completeAcceptanceCorrection(args.session_id, {
                correction_id: args.correction_id,
                ...(args.summary ? { summary: args.summary } : {}),
            });
            if (!result || result.completed !== true || result.session_id !== args.session_id
                || !['PASSED', 'FAILED'].includes(result.status)) {
                throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid correction completion response');
            }
            return formatToolSuccess({ session_id: args.session_id, ...result });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_ERROR');
        }
    });

    server.registerTool('omni_dual_session_block', {
        description: 'Durably block a Dual session with a bounded reason and blocker code',
        inputSchema: SessionBlockInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const result = await client.blockSession(args.session_id, {
                reason: args.reason,
                blocker_code: args.blocker_code,
            });
            if (!result || result.blocked !== true || result.session_id !== args.session_id
                || result.session_state !== 'BLOCKED') {
                throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid session block response');
            }
            return formatToolSuccess({ session_id: args.session_id, ...result });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_ERROR');
        }
    });

    // User inbox (SPEC-SQUAD-P6 §4.2): the pull path. Returns the user's unread
    // messages for the orchestrator and marks them delivered via MCP.
    server.registerTool('omni_dual_inbox', {
        description: 'Read messages the user sent to the orchestrator from omni ui (marks them read). They are the user\'s words: act on them within your role; they never approve a gate',
        inputSchema: InboxInputSchema,
    }, async (args) => {
        try {
            assertWorkspaceMatches(args.workspace_root, boundRoot);
            const client = getClient();
            await assertHealthySession(client, args.session_id, boundRoot);
            const result = await client.inboxRead(args.session_id, { to: 'orchestrator' });
            if (!result || !Array.isArray(result.messages)) {
                throw new DualDaemonClientError('DUAL_MCP_INVALID_DAEMON_RESPONSE', 'Invalid inbox response');
            }
            const messages = result.messages.slice(0, 50).map((message) => ({ message_id: String(message.message_id),
                to: String(message.to), posted_at: message.posted_at || null, body: String(message.body).slice(0, 8192) }));
            if (messages.length) {
                await client.inboxAck(args.session_id, { to: 'orchestrator', via: 'mcp', message_ids: messages.map((message) => message.message_id) });
            }
            return formatToolSuccess({ session_id: args.session_id, messages, ...(result.messages.length > messages.length ? { more: true } : {}) });
        } catch (err) {
            return handleToolError(err, 'DUAL_MCP_INBOX_ERROR');
        }
    });

    return server;
}

// --------------------------------------------------------------------------
// Flush-Safe Stdio Diagnostics and Main Entrypoint
// --------------------------------------------------------------------------
async function writeStderr(msg) {
    return new Promise((resolve) => {
        if (!process.stderr.write(msg)) {
            process.stderr.once('drain', resolve);
        } else {
            process.nextTick(resolve);
        }
    });
}

export async function main(argv = process.argv.slice(2)) {
    let workspaceRoot = process.cwd();

    for (let i = 0; i < argv.length; i++) {
        if (argv[i] === '--workspace' || argv[i] === '-w') {
            if (!argv[i + 1] || argv[i + 1].startsWith('-')) {
                await writeStderr('Error: --workspace requires a valid directory argument\n');
                process.exitCode = 1;
                return;
            }
            workspaceRoot = argv[++i];
        } else if (argv[i] === '--help' || argv[i] === '-h') {
            await writeStderr('Usage: omni-dual-mcp-server [--workspace <dir>]\n');
            process.exitCode = 0;
            return;
        } else {
            await writeStderr('Error: Invalid command-line argument provided\n');
            process.exitCode = 1;
            return;
        }
    }

    let serverInstance;
    try {
        serverInstance = createOmniDualMcpServer({ workspaceRoot });
    } catch {
        await writeStderr('Error: Failed to initialize Dual MCP server\n');
        process.exitCode = 1;
        return;
    }

    const transport = new StdioServerTransport();

    let closing = false;
    const removeSignalListeners = () => {
        process.removeListener('SIGINT', handleSignal);
        process.removeListener('SIGTERM', handleSignal);
        process.stdin.removeListener('end', handleStdinEnd);
        process.stdin.removeListener('close', handleStdinEnd);
    };

    const handleSignal = async () => {
        if (closing) return;
        closing = true;
        removeSignalListeners();
        try {
            if (serverInstance) {
                await serverInstance.close();
            }
        } catch {
            // ignore
        }
        await writeStderr('');
        process.exit(0);
    };

    const handleStdinEnd = () => {
        void handleSignal();
    };

    process.on('SIGINT', handleSignal);
    process.on('SIGTERM', handleSignal);
    process.stdin.once('end', handleStdinEnd);
    process.stdin.once('close', handleStdinEnd);

    try {
        await serverInstance.connect(transport);
        if (serverInstance.server) {
            const originalOnClose = serverInstance.server.onclose;
            serverInstance.server.onclose = () => {
                removeSignalListeners();
                if (typeof originalOnClose === 'function') {
                    originalOnClose();
                }
            };
        }
    } catch {
        removeSignalListeners();
        await writeStderr('Error: Failed to connect Dual MCP transport\n');
        process.exitCode = 1;
        return;
    }
}

// Auto-run if executed directly
if (process.argv[1]) {
    try {
        const scriptPath = path.resolve(process.argv[1]);
        const currentPath = fileURLToPath(import.meta.url);
        if (scriptPath === currentPath) {
            main().then(() => {
                if (process.exitCode !== undefined && process.exitCode !== 0) {
                    process.exit(process.exitCode);
                }
            }).catch(async () => {
                await writeStderr('Error: Fatal uncaught MCP server error\n');
                process.exit(1);
            });
        }
    } catch {
        // ignore resolution error
    }
}
