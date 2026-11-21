'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { z } = require('zod');
const { orderedTasks } = require('./task-scheduler');
const { ExternalOperationSchema, exactExternalOperation } = require('./external-operations');
// Keep the acceptance contract canonical in acceptance-policy.js while making
// it available to every public contract boundary (plan, daemon, and MCP).
const {
    AcceptancePolicySchema,
    ReviewExecutionSchema,
    ReviewAttestationSchema,
    validateAcceptancePolicy,
} = require('./acceptance-policy');

const TASK_ID_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
const GIT_OBJECT_PATTERN = /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
const SHA256_PATTERN = /^[0-9a-f]{64}$/;

const TaskIdSchema = z.string().regex(TASK_ID_PATTERN);
const GitObjectIdSchema = z.string().regex(GIT_OBJECT_PATTERN);
const Sha256Schema = z.string().regex(SHA256_PATTERN);
const RepoPathSchema = z.string().min(1);
const StrictPlanRepoPathSchema = z.string().min(1).max(512).refine((candidate) => {
    if (candidate.includes('\0') || candidate.includes(':')) return false;
    if (path.isAbsolute(candidate) || path.win32.isAbsolute(candidate) || path.posix.isAbsolute(candidate)) return false;
    const slashPath = candidate.replace(/\\/g, '/');
    const segments = slashPath.split('/');
    if (segments.some((segment) => segment === '..' || segment.length === 0)) return false;
    const normalized = path.posix.normalize(slashPath).replace(/^\.\//, '');
    return normalized.length > 0 && normalized !== '.' && !normalized.startsWith('../');
}, 'must be a safe repository-relative path');
const PhaseSchema = z.enum(['preflight', 'scout', 'spec', 'route', 'implement', 'scope', 'review']);
const StateSchema = z.enum([
    'NEW',
    'PREFLIGHT_SAFE',
    'SCOUT_VALID',
    'SPEC_VALID',
    'ROUTED',
    'CODEX_OWNED',
    'IMPLEMENT_VALID',
    'SCOPE_VALID',
    'REVIEW_VALID',
    'CODEX_QC',
]);

const GitCorrelationShape = {
    schema_version: z.literal(1),
    task_id: TaskIdSchema,
    expected_base_commit: GitObjectIdSchema,
};

const SnapshotCorrelationShape = {
    schema_version: z.literal(1),
    task_id: TaskIdSchema,
    expected_baseline: z.object({
        kind: z.literal('snapshot'),
        id: Sha256Schema,
    }).strict(),
};

function createCorrelatedSchema(fields, coverageFields = null) {
    const legacy = [
        z.object({
            ...GitCorrelationShape,
            ...fields,
        }).strict(),
        z.object({
            ...SnapshotCorrelationShape,
            ...fields,
        }).strict(),
    ];
    if (!coverageFields) return z.union(legacy);
    return z.union([...legacy, ...[GitCorrelationShape, SnapshotCorrelationShape].map(correlation => z.object({
        ...correlation, schema_version: z.literal(2), ...fields, ...coverageFields,
    }).strict())]);
}

const ValidationCommandSchema = z.object({
    program: z.string().min(1),
    args: z.array(z.string()),
    cwd: z.string().min(1).default('.'),
}).strict();

const DualPlanValidationCommandSchema = z.object({
    program: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/u),
    args: z.array(z.string().max(256).refine((arg) => !arg.includes('\0'), 'must not contain NUL')).max(100),
    cwd: z.union([z.literal('.'), StrictPlanRepoPathSchema]),
}).strict();

const BehaviorEvidenceMappingSchema = z.object({
    requirements_path: StrictPlanRepoPathSchema,
    evidence_path: StrictPlanRepoPathSchema,
}).strict();

// Owner tokens (SPEC-SQUAD-P3 §3, as implemented): 'codex'/'agy' (plans, ledger) and
// 'codex'/'gemini' (routes) stay as internal slot ids so the hash-chained ledger and
// every existing event keep their meaning. Plans and routes may name the role instead;
// which CLI actually fills the worker slot comes from the squad binding, not the token.
const PLAN_OWNER_ALIASES = Object.freeze({ orchestrator: 'codex', worker: 'agy' });
const ROUTE_OWNER_ALIASES = Object.freeze({ orchestrator: 'codex', worker: 'gemini', agy: 'gemini' });
const OWNER_ROLES = Object.freeze({ codex: 'orchestrator', agy: 'worker', gemini: 'worker' });
const normalizePlanOwner = (value) => (typeof value === 'string' && PLAN_OWNER_ALIASES[value]) || value;
const normalizeRouteOwner = (value) => (typeof value === 'string' && ROUTE_OWNER_ALIASES[value]) || value;
const ownerRole = (token) => OWNER_ROLES[token] || null;
// Input enum lists every accepted spelling so MCP tool listings advertise the role names.
const WorkerIdSchema = z.string().regex(/^worker-[1-9][0-9]?$/);
const PlanOwnerSchema = z.enum(['orchestrator', 'worker', 'codex', 'agy']).transform(normalizePlanOwner);

const DualPlanTaskSchema = z.object({
    task_id: TaskIdSchema,
    title: z.string().min(1).max(256),
    owner: PlanOwnerSchema,
    goal: z.string().min(1).max(1024),
    model: z.string().min(1).max(128).optional(),
    effort: z.string().min(1).max(128).optional(),
    // SPEC-SQUAD-P5 §3: which bound worker runs this task (default: worker-1).
    worker: WorkerIdSchema.optional(),
    execution_mode: z.enum(['shared', 'isolated']).optional(),
    dependency_mode: z.enum(['none', 'npm-ci']).optional(),
    depends_on: z.array(TaskIdSchema).max(100).optional(),
    category: z.string().min(1).max(128),
    complexity: z.string().min(1).max(128),
    risk: z.string().min(1).max(128),
    allowed_files: z.array(StrictPlanRepoPathSchema).min(1).max(100),
    context_files: z.array(StrictPlanRepoPathSchema).max(100),
    external_operations: z.array(ExternalOperationSchema).max(20).optional(),
    deny_patterns: z.array(z.string().min(1).max(256)).max(100),
    validation_commands: z.array(DualPlanValidationCommandSchema).max(50),
    behavior_commands: z.array(DualPlanValidationCommandSchema).max(50).optional(),
    qc_evidence: BehaviorEvidenceMappingSchema.optional(),
}).strict().superRefine((task, ctx) => {
    for (const grant of task.external_operations || []) {
        if (!exactExternalOperation({ ...task, state: 'ROUTED' }, grant.tool_name, grant.tool_input)) {
            ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['external_operations'], message: 'External grant requires unique exact Codex/shared scope' });
        }
    }
    if (task.dependency_mode === 'npm-ci' && (task.execution_mode !== 'isolated'
        || task.allowed_files.some((file) => ['package.json', 'package-lock.json'].includes(file.toLowerCase())))) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['dependency_mode'], message: 'Private npm-ci requires isolated execution and immutable package/lock inputs' });
    }
    if ((task.depends_on || []).length && task.execution_mode !== 'isolated') {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['depends_on'], message: 'Dependencies require isolated worker execution' });
    }
    if (task.execution_mode === 'isolated' && (task.owner !== 'agy' || task.risk.toLowerCase() !== 'low'
        || task.complexity.toLowerCase() === 'high' || task.allowed_files.length > 10
        || ['architecture', 'migration', 'security', 'ambiguous', 'database', 'infra', 'review', 'design', 'auth'].includes(task.category.toLowerCase()))) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['execution_mode'], message: 'Isolated execution requires an eligible low-risk AGY worker slice; controller work stays outside this worker graph' });
    }
    if (['setup', 'planning', 'qa', 'review', 'verification'].includes(task.category.toLowerCase())) {
        ctx.addIssue({
            code: z.ZodIssueCode.custom,
            path: ['category'],
            message: 'setup/planning/QA/review belong to the bootstrap controller or completion gates, not execution tasks',
        });
    }
    if (task.owner === 'agy' && task.allowed_files.length > 10) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['allowed_files'], message: 'AGY tasks require 1-10 allowed_files' });
    }
    if (task.owner === 'agy' && task.validation_commands.length === 0) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['validation_commands'], message: 'AGY tasks require validation_commands' });
    }
});

const DualPlanManifestV1Schema = z.object({
    schema_version: z.literal(1),
    plan_revision: z.number().int().positive().max(100000),
    acceptance_policy: AcceptancePolicySchema,
    tasks: z.array(DualPlanTaskSchema).min(1).max(500),
}).strict().superRefine((manifest, ctx) => {
    const seen = new Set();
    let agyTasks = 0;
    for (let index = 0; index < manifest.tasks.length; index++) {
        const task = manifest.tasks[index];
        const taskId = task.task_id;
        if (task.owner === 'agy') agyTasks++;
        if (seen.has(taskId)) {
            ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['tasks', index, 'task_id'], message: `duplicate task_id: ${taskId}` });
        }
        seen.add(taskId);
    }
    try {
        validateAcceptancePolicy(manifest.acceptance_policy, { taskIds: [...seen] });
    } catch (error) {
        ctx.addIssue({
            code: z.ZodIssueCode.custom,
            path: ['acceptance_policy'],
            message: error.message,
        });
    }
    if (agyTasks > 1 && manifest.tasks.some((task) => task.execution_mode !== 'isolated')) {
        ctx.addIssue({
            code: z.ZodIssueCode.custom,
            path: ['tasks'],
            message: 'Multiple AGY tasks require an all-isolated graph; a Codex/shared task requires a single AGY slice',
        });
    }
    try { orderedTasks(manifest.tasks); }
    catch (error) { ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['tasks'], message: error.message }); }
});

// Coverage is a versioned authority boundary. Never retry a malformed v2 as v1.
const DecisionIdSchema = z.string().regex(/^[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+$/u);
const CoverageBindingSchema = z.object({
    path: StrictPlanRepoPathSchema,
    sha256: Sha256Schema,
    catalog_version: z.literal(1),
}).strict();
const DualPlanTaskV2Schema = DualPlanTaskSchema.safeExtend({
    decision_ids: z.array(DecisionIdSchema).max(1000).refine(ids => new Set(ids).size === ids.length, 'duplicate decision_ids'),
});
const DualPlanManifestV2Schema = DualPlanManifestV1Schema.safeExtend({
    schema_version: z.literal(2),
    coverage: CoverageBindingSchema,
    tasks: z.array(DualPlanTaskV2Schema).min(1).max(500),
});
const DualPlanManifestSchema = z.discriminatedUnion('schema_version', [DualPlanManifestV1Schema, DualPlanManifestV2Schema]);
const DecisionLogEntrySchema = z.object({
    dimension_id: DecisionIdSchema,
    chosen_value: z.unknown(),
    rationale: z.string().min(1),
    evidence_refs: z.array(z.string().min(1)).min(1),
}).strict();
const DecisionLogSchema = z.array(DecisionLogEntrySchema).superRefine((entries, ctx) => {
    const ids = new Set();
    entries.forEach((entry, index) => {
        if (ids.has(entry.dimension_id)) ctx.addIssue({ code: z.ZodIssueCode.custom, path: [index, 'dimension_id'], message: 'duplicate dimension_id' });
        ids.add(entry.dimension_id);
    });
});
const CoverageSourceSchema = z.object({
    kind: z.enum(['user', 'approval', 'repository']), ref: z.string().min(1),
    excerpt: z.string().optional(), conflict: z.boolean().optional(), path: StrictPlanRepoPathSchema.optional(),
    section: z.string().min(1).optional(), digest: Sha256Schema.optional(),
}).strict().superRefine((source, ctx) => {
    if (source.kind === 'repository' && (!source.path || !source.section || !source.digest)) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Repository conventions require path, section and digest' });
    }
});
const CoverageDimensionSchema = z.object({
    id: DecisionIdSchema,
    state: z.enum(['unresolved', 'pinned', 'delegated', 'not_applicable']),
    value: z.unknown().optional(), proposal: z.unknown().optional(),
    sources: z.array(CoverageSourceSchema), reason: z.string().min(1).optional(),
    constraints: z.array(z.union([z.string().min(1), z.record(z.string(), z.unknown())])).optional(),
    label: z.string().min(1).optional(),
    conflicts: z.array(z.unknown()).optional(), source_conflict: z.boolean().optional(),
    value_schema: z.record(z.string(), z.unknown()).optional(),
    shared_decision: DecisionIdSchema.optional(),
}).strict().superRefine((dimension, ctx) => {
    if (dimension.state !== 'unresolved' && !dimension.sources.length) ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Resolved decisions require sources' });
    if (dimension.state === 'pinned' && !Object.hasOwn(dimension, 'value')) ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Pinned decisions require a value' });
    if (dimension.state === 'delegated' && (!dimension.constraints || !dimension.sources.some(s => ['user', 'approval'].includes(s.kind)))) ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Delegation requires constraints and explicit user authorization' });
    for (const [field, state] of [['value', 'pinned'], ['proposal', 'unresolved'], ['constraints', 'delegated']]) {
        if (Object.hasOwn(dimension, field) && dimension.state !== state) ctx.addIssue({ code: z.ZodIssueCode.custom, path: [field], message: `${field} is only permitted for ${state}` });
    }
    if (dimension.state === 'not_applicable' && !dimension.reason) ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Exclusions require a reason' });
});
const SpecCoverageSchema = z.object({
    schema_version: z.literal(1), catalog_version: z.literal(1), revision: z.number().int().positive(),
    app_types: z.array(z.string().min(1)), classification_sources: z.array(z.string().min(1)).min(1),
    dimensions: z.array(CoverageDimensionSchema),
}).strict().superRefine((artifact, ctx) => {
    const ids = artifact.dimensions.map(d => d.id);
    if (new Set(ids).size !== ids.length) ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['dimensions'], message: 'duplicate dimension IDs' });
});

const SpecCoverageGateStateSchema = z.enum(['LEGACY_UNCHECKED', 'DRAFT', 'AWAITING_APPROVAL', 'PASSED', 'STALE', 'INVALID']);
const CoverageReceiptSchema = z.object({
    revision_id: TaskIdSchema.optional(), attempt: z.number().int().positive().optional(), task_id: TaskIdSchema.optional(),
    contract_digest: Sha256Schema.optional(), semantic_digest: Sha256Schema.optional(),
    supersedes_receipt_digest: Sha256Schema.optional(), carried_forward_receipt_digest: Sha256Schema.optional(),
    schema_version: z.literal(1), request_id: z.string().min(1),
    actor: z.string().min(1), source: z.string().min(1), timestamp: z.string().datetime({ offset: true }),
    session_id: z.string().min(1), workspace: z.string().min(1), catalog_version: z.literal(1),
    coverage_digest: Sha256Schema, approved_digest: Sha256Schema,
    reconnaissance_digest: Sha256Schema.optional(),
    plan_revision: z.number().int().positive(), task_ids: z.array(TaskIdSchema).min(1),
    baseline: z.union([z.object({ kind: z.enum(['git', 'snapshot']), id: z.string().min(1) }).strict(), z.null()]),
    decisions: z.array(z.object(CoverageDimensionSchema.shape).partial().required({ id: true, state: true }).strict()),
    approved_artifact: SpecCoverageSchema,
}).strict();

const ContextSchema = createCorrelatedSchema({
    summary: z.string().min(1),
    relevant_files: z.array(z.object({
        path: RepoPathSchema,
        description: z.string(),
    }).strict()),
    exact_symbols: z.array(z.object({
        name: z.string().min(1),
        file: RepoPathSchema,
        verified: z.boolean(),
        kind: z.string().optional(),
    }).strict()),
    validation_commands: z.array(z.string()),
    constraints: z.array(z.string()),
    risks: z.array(z.string()),
    open_questions: z.array(z.string()),
    research_trace: z.array(z.object({
        question: z.string().min(1),
        source: z.string().min(1),
        source_type: z.enum(['REPOSITORY', 'OFFICIAL_DOCS', 'TEST_OUTPUT']),
        conclusion: z.string().min(1),
    }).strict()).min(2),
    alternatives_considered: z.array(z.object({
        option: z.string().min(1),
        tradeoff: z.string().min(1),
    }).strict()).min(2),
    failure_modes: z.array(z.string().min(1)).min(1),
}, {
    coverage_findings: z.array(z.object({
        dimension_id: DecisionIdSchema, reason: z.string().min(1),
        proposal: z.unknown().optional(), value_schema: z.record(z.string(), z.unknown()).optional(),
        evidence_refs: z.array(z.string().min(1)),
    }).strict()),
});

const TaskHandoffRejectionFindingsSchema = z.array(z.object({
    id: TaskIdSchema,
    file: StrictPlanRepoPathSchema,
    line: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
    requirement_id: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/),
    description: z.string().min(1).max(2048).refine((value) => value.trim().length > 0),
}).strict()).min(1).max(32);

const SpecSchema = createCorrelatedSchema({
    goal: z.string().min(1),
    dependency_mode: z.enum(['none', 'npm-ci']).optional(),
    allowed_files: z.array(RepoPathSchema).min(1),
    generated_outputs: z.array(RepoPathSchema).max(100).optional(),
    context_files: z.array(StrictPlanRepoPathSchema).max(100).optional(),
    correction_context: z.object({ attempt: z.number().int().min(2).max(Number.MAX_SAFE_INTEGER), reason: z.string().min(1).max(2048),
        previous_binding_sha256: Sha256Schema.nullable(), outcome_code: z.string().min(1).max(128),
        // The previous attempt's rejection findings, verbatim, so the worker sees what to fix.
        findings: TaskHandoffRejectionFindingsSchema.optional(),
        // O6: the workspace starts from this attempt's candidate for these files.
        carried_from_attempt: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER).optional(),
        carried_files: z.array(RepoPathSchema).min(1).max(100).optional() }).strict().optional(),
    deny_patterns: z.array(z.string().min(1)),
    validation_commands: z.array(ValidationCommandSchema).min(1),
    behavior_commands: z.array(ValidationCommandSchema).max(50).optional(),
    qc_evidence: BehaviorEvidenceMappingSchema.optional(),
    risk_flags: z.array(z.string()),
    permission_authority: z.literal('dual-init-dangerous-auto-v1'),
});

const RouteSchema = createCorrelatedSchema({
    owner: z.enum(['orchestrator', 'worker', 'codex', 'gemini', 'agy']).transform(normalizeRouteOwner),
    model: z.string().min(1).nullable(),
    effort: z.string().min(1).nullable(),
    token_budget: z.number().int().positive().nullable(),
    allowed_files: z.array(RepoPathSchema),
    reason: z.string().min(1),
});

const EvidenceSchema = createCorrelatedSchema({
    status: z.enum(['SUCCESS', 'FAILURE', 'BLOCKED']),
    modified_files: z.array(RepoPathSchema),
    command_outputs: z.array(z.object({
        command: z.string(),
        exit_code: z.number().int(),
        output: z.string(),
    }).strict()),
    unverified_items: z.array(z.string()),
    self_review: z.object({
        checks: z.array(z.string().min(1)).min(3),
        remaining_risks: z.array(z.string()),
    }).strict(),
}, { decision_log: DecisionLogSchema });

const ReviewSchema = createCorrelatedSchema({
    recommendation: z.enum(['APPROVE', 'NEEDS_FIX', 'REJECT']),
    risk_level: z.enum(['LOW', 'MEDIUM', 'HIGH', 'CRITICAL']),
    findings: z.array(z.object({
        file: RepoPathSchema,
        line: z.number().int().positive().optional(),
        description: z.string().min(1),
        severity: z.enum(['INFO', 'WARNING', 'ERROR']),
    }).strict()),
    review_checks: z.array(z.string().min(1)).min(3),
    challenge_summary: z.string().min(1),
}, {
    coverage_findings: z.array(z.object({
        dimension_id: DecisionIdSchema,
        severity: z.enum(['INFO', 'WARNING', 'ERROR']),
        description: z.string().min(1), evidence_refs: z.array(z.string().min(1)),
    }).strict()),
    constraint_findings: z.array(z.object({
        dimension_id: DecisionIdSchema, constraint: z.string().min(1),
        satisfied: z.boolean(), evidence_ref: z.string().min(1),
    }).strict()),
    coverage_checks: z.array(z.object({
        dimension_id: DecisionIdSchema, satisfied: z.boolean(),
        description: z.string().min(1), evidence_refs: z.array(z.string().min(1)).min(1),
    }).strict()),
});

const GitEventBaseShape = {
    ...GitCorrelationShape,
    event_id: z.string().uuid(),
    sequence: z.number().int().positive(),
    timestamp: z.string().datetime({ offset: true }),
};

const SnapshotEventBaseShape = {
    ...SnapshotCorrelationShape,
    event_id: z.string().uuid(),
    sequence: z.number().int().positive(),
    timestamp: z.string().datetime({ offset: true }),
};

const EventSchema = z.union([
    z.object({
        ...GitEventBaseShape,
        type: z.literal('transaction.created'),
        state: z.literal('NEW'),
    }).strict(),
    z.object({
        ...SnapshotEventBaseShape,
        type: z.literal('transaction.created'),
        state: z.literal('NEW'),
    }).strict(),
    z.object({
        ...GitEventBaseShape,
        type: z.literal('phase.started'),
        phase: PhaseSchema,
        attempt: z.number().int().positive(),
    }).strict(),
    z.object({
        ...SnapshotEventBaseShape,
        type: z.literal('phase.started'),
        phase: PhaseSchema,
        attempt: z.number().int().positive(),
    }).strict(),
    z.object({
        ...GitEventBaseShape,
        type: z.literal('phase.completed'),
        phase: PhaseSchema,
        attempt: z.number().int().positive(),
        from_state: StateSchema,
        to_state: StateSchema,
        artifact_hashes: z.record(z.string(), Sha256Schema),
        review_manifest_hash: Sha256Schema.optional(),
        warnings: z.array(z.string()).default([]),
        capability_evidence: z.object({
            agy_version: z.string().min(1),
            agy_model: z.string().min(1),
        }).strict().optional(),
    }).strict(),
    z.object({
        ...SnapshotEventBaseShape,
        type: z.literal('phase.completed'),
        phase: PhaseSchema,
        attempt: z.number().int().positive(),
        from_state: StateSchema,
        to_state: StateSchema,
        artifact_hashes: z.record(z.string(), Sha256Schema),
        review_manifest_hash: Sha256Schema.optional(),
        warnings: z.array(z.string()).default([]),
        capability_evidence: z.object({
            agy_version: z.string().min(1),
            agy_model: z.string().min(1),
        }).strict().optional(),
    }).strict(),
    z.object({
        ...GitEventBaseShape,
        type: z.literal('phase.failed'),
        phase: PhaseSchema,
        attempt: z.number().int().positive(),
        error_code: z.string().min(1),
        retryable: z.boolean(),
        settlement: z.boolean().optional(),
        evidence: z.enum(['written', 'reused']).optional(),
        evidence_path: z.string().min(1).optional(),
    }).strict(),
    z.object({
        ...SnapshotEventBaseShape,
        type: z.literal('phase.failed'),
        phase: PhaseSchema,
        attempt: z.number().int().positive(),
        error_code: z.string().min(1),
        retryable: z.boolean(),
        settlement: z.boolean().optional(),
        evidence: z.enum(['written', 'reused']).optional(),
        evidence_path: z.string().min(1).optional(),
    }).strict(),
    z.object({
        ...GitEventBaseShape,
        type: z.literal('handoff.completed'),
        owner: z.literal('codex'),
        from_state: z.enum(['ROUTED', 'REVIEW_VALID']),
        to_state: z.enum(['CODEX_OWNED', 'CODEX_QC']),
        reason: z.enum(['codex_route', 'final_qc']),
    }).strict(),
    z.object({
        ...SnapshotEventBaseShape,
        type: z.literal('handoff.completed'),
        owner: z.literal('codex'),
        from_state: z.enum(['ROUTED', 'REVIEW_VALID']),
        to_state: z.enum(['CODEX_OWNED', 'CODEX_QC']),
        reason: z.enum(['codex_route', 'final_qc']),
    }).strict(),
]);

const UsageSchema = z.object({
    input_tokens: z.number().int().nonnegative().nullable(),
    output_tokens: z.number().int().nonnegative().nullable(),
    thinking_tokens: z.number().int().nonnegative().nullable(),
}).strict();

const AttemptMetaSchema = createCorrelatedSchema({
    transport: z.enum(['process', 'discussion']).optional(),
    discussionRecovery: z.enum(['reconciled-retry', 'failed-retry']).optional(),
    discussionCorrection: z.enum(['schema-nudge']).optional(),
    messageId: z.string().optional(),
    responseMessageId: z.string().optional(),
    phase: PhaseSchema,
    attempt: z.number().int().positive(),
    package_version: z.string().min(1),
    // M1: the worker's real CLI; `agy_version` is that CLI's version, whatever it is.
    worker_runtime: z.string().regex(/^[a-z][a-z0-9-]{0,31}$/).optional(),
    resolved_model: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._:[\]-]{0,127}$/).optional(),
    agy_version: z.string().min(1),
    started_at: z.string().datetime({ offset: true }),
    ended_at: z.string().datetime({ offset: true }),
    duration_ms: z.number().int().nonnegative(),
    exit_code: z.number().int().nullable(),
    timed_out: z.boolean(),
    cwd: z.string().min(1),
    redacted_argv: z.array(z.string()),
    shell: z.literal(false),
    input_sha256: Sha256Schema,
    schema_sha256: Sha256Schema,
    // Tokens the worker CLI reported for this turn (SPEC-SQUAD-P5 §5); recorded, not enforced.
    usage: UsageSchema.optional(),
});

const BaselineIdentitySchema = z.discriminatedUnion('kind', [
    z.object({ kind: z.literal('git'), id: GitObjectIdSchema }).strict(),
    z.object({ kind: z.literal('snapshot'), id: Sha256Schema }).strict(),
]);

const GateStatusSchema = z.enum([
    'PASSED', 'FAILED', 'BLOCKED', 'UNAVAILABLE', 'OPTIONAL_SKIPPED',
]);

const SessionStateSchema = z.enum([
    'DISCOVERED', 'CAPABILITY_SAFE', 'INTERVIEWING', 'PLANNED',
    'EXECUTING', 'ACCEPTANCE', 'VERIFIED', 'BLOCKED',
]);

// State names predate squad roles and stay as-is (SPEC-SQUAD-P3 §3.2): AGY_* = the worker
// (any runtime) in scout/implement/review; CODEX_IMPLEMENT = the orchestrator doing a task
// itself; CODEX_QC = the qc phase owner.
const TaskAuthorityStateSchema = z.enum([
    'REGISTERED', 'ROUTED', 'AGY_SCOUT', 'AGY_IMPLEMENT', 'SCOPE_VALID',
    'AGY_REVIEW', 'CODEX_IMPLEMENT', 'CODEX_QC', 'TASK_VERIFIED', 'BLOCKED',
]);

const PACKAGE_MANAGER_PROGRAMS = ['npm', 'pnpm', 'yarn', 'bun'];
const PackageManagerProgramSchema = z.enum(['auto', ...PACKAGE_MANAGER_PROGRAMS]);
const NativeSetupProgramSchema = z.string().min(1).refine(
    (program) => {
        const lower = program.toLowerCase();
        return !PACKAGE_MANAGER_PROGRAMS.some((manager) => (
            lower === manager ||
            lower === `${manager}.cmd` ||
            lower === `${manager}.bat` ||
            lower === `${manager}.ps1`
        ));
    },
    { message: 'Package-manager identifiers require kind "package-manager"' }
);

const SetupActionSchema = z.discriminatedUnion('kind', [
    z.object({
        kind: z.literal('native'),
        program: NativeSetupProgramSchema,
        args: z.array(z.string()),
        cwd: RepoPathSchema.default('.'),
    }).strict(),
    z.object({
        kind: z.literal('node-cli'),
        program: z.string().min(1),
        args: z.array(z.string()),
        cwd: RepoPathSchema.default('.'),
    }).strict(),
    z.object({
        kind: z.literal('package-manager'),
        program: PackageManagerProgramSchema,
        args: z.array(z.string()),
        cwd: RepoPathSchema.default('.'),
    }).strict(),
]);

const ApprovalPhaseSchema = z.enum(['spec', 'plan', 'integrate']);
const ApprovalGateIdSchema = z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._:-]{0,159}$/);
// A role that can take a user message, and who a message is addressed to (SPEC-SQUAD-P6 §4).
const MessageRoleSchema = z.union([z.enum(['orchestrator', 'reviewer']), WorkerIdSchema]);
const MessageRecipientSchema = z.union([MessageRoleSchema, z.literal('all')]);

const SessionEventBaseShape = {
    revision_id: TaskIdSchema.optional(),
    schema_version: z.literal(2),
    event_id: z.string().uuid(),
    causation_id: z.string().uuid(),
    sequence: z.number().int().positive(),
    workspace_id: z.string().min(1),
    session_id: z.string().min(1),
    plan_revision: z.number().int().positive(),
    expected_baseline: BaselineIdentitySchema,
    timestamp: z.string().datetime({ offset: true }),
};

const TaskHandoffRejectionInputSchema = z.object({
    session_id: z.string().min(1).max(128),
    task_id: TaskIdSchema,
    plan_revision: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
    expected_attempt: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
    request_id: TaskIdSchema,
    expected_handoff_sha256: Sha256Schema,
    expected_result_sha256: Sha256Schema,
    findings: TaskHandoffRejectionFindingsSchema,
}).strict().refine((value) => Buffer.byteLength(JSON.stringify(value), 'utf8') <= 64 * 1024,
    'rejection request exceeds the existing 64 KiB request limit');

const AcceptanceCorrectionStartedCurrentSchema = z.object({
    ...SessionEventBaseShape,
    type: z.literal('acceptance.correction.started'),
    correction_id: z.string().uuid(), task_id: TaskIdSchema,
    attempt: z.number().int().min(1).max(3),
    allowed_files: z.array(RepoPathSchema).min(1).max(10),
    reason: z.string().min(1).max(2048),
    validation_commands: z.array(ValidationCommandSchema).min(1).max(50),
    expected_sequence: z.number().int().nonnegative(), start_fingerprint: Sha256Schema,
    start_state_sha256: Sha256Schema, start_files: z.array(RepoPathSchema),
    start_state_entries: z.record(z.string(), z.object({ sha256: Sha256Schema, mode: z.number().int().nonnegative() }).nullable()),
    failure_check_id: z.string().min(1).max(128), failure_sequence: z.number().int().positive(),
    failure_evidence_sha256: Sha256Schema, failure_result_sha256: Sha256Schema,
}).strict();

const AcceptanceCorrectionStartedLegacySchema = z.object({
    ...SessionEventBaseShape,
    type: z.literal('acceptance.correction.started'),
    correction_id: z.string().uuid(), task_id: TaskIdSchema,
    attempt: z.number().int().min(1).max(3),
    allowed_files: z.array(RepoPathSchema).min(1).max(10),
    reason: z.string().min(1).max(2048),
}).strict();

const RevisionContractSchema = z.object({
    schema_version: z.literal(2), reason: z.string().min(1).max(4096),
    allowed_files: z.array(StrictPlanRepoPathSchema).min(1).max(100),
    affected_dimensions: z.array(z.string().min(1)).min(1), acceptance_criteria: z.array(z.string().min(1)).min(1),
    validation_commands: z.array(ValidationCommandSchema).max(50), parent_version_id: Sha256Schema,
    source_fingerprint: Sha256Schema, changes: z.literal('files'), dependency_contract_changed: z.literal(false),
    candidate_plan: DualPlanManifestV2Schema.optional(),
    spec_coverage: SpecCoverageSchema.optional(), coverage_receipt: CoverageReceiptSchema.optional(),
    superseded_acceptance_criteria: z.array(z.string().min(1)).optional(),
    semantic_delta: z.object({ previous_digest: Sha256Schema, approved_digest: Sha256Schema, approved_by: z.literal('user') }).strict().optional(),
}).strict();
const RevisionApprovalSchema = z.object({ approved_by: z.literal('user'), grant_id: TaskIdSchema,
    revision_id: TaskIdSchema, parent_version_id: Sha256Schema, contract_sha256: Sha256Schema,
    source_fingerprint: Sha256Schema }).strict();
const RevisionEvidenceSchema = z.object({
    candidate_sha256: Sha256Schema, kind: z.enum(['context', 'handoff', 'qc', 'promotion', 'integration']),
    reference: StrictPlanRepoPathSchema, sha256: Sha256Schema,
}).strict();
const RevisionBindingShape = { task_id: TaskIdSchema, revision_id: TaskIdSchema, parent_version_id: Sha256Schema,
    contract_sha256: Sha256Schema, source_fingerprint: Sha256Schema };

const SessionEventSchema = z.discriminatedUnion('type', [
    z.object({ ...SessionEventBaseShape, ...RevisionBindingShape, type: z.literal('task.revision.requested'),
        source_evidence: z.object({ reference: StrictPlanRepoPathSchema, sha256: Sha256Schema }).strict().optional(),
        request_id: TaskIdSchema, request_sha256: Sha256Schema, expected_sequence: z.number().int().nonnegative(),
        contract: RevisionContractSchema, approval: RevisionApprovalSchema }).strict(),
    z.object({ ...SessionEventBaseShape, ...RevisionBindingShape, type: z.literal('task.revision.started'),
        grant_id: TaskIdSchema, expected_sequence: z.number().int().nonnegative(),
        source_evidence: z.object({ reference: StrictPlanRepoPathSchema, sha256: Sha256Schema }).strict() }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.revision.phase.changed'), task_id: TaskIdSchema,
        revision_id: TaskIdSchema, attempt: z.number().int().positive(), from: z.enum(['EXECUTING', 'WAITING_CONTEXT', 'QC', 'READY']),
        to: z.enum(['EXECUTING', 'WAITING_CONTEXT', 'QC', 'READY', 'PROMOTING']), evidence: RevisionEvidenceSchema }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.revision.failed'), task_id: TaskIdSchema,
        revision_id: TaskIdSchema, attempt: z.number().int().positive(), reason: z.string().min(1).max(4096),
        rollback_evidence: z.object({ reference: StrictPlanRepoPathSchema, sha256: Sha256Schema }).strict().optional() }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.revision.cancelled'), task_id: TaskIdSchema,
        revision_id: TaskIdSchema, attempt: z.number().int().positive(), reason: z.string().min(1).max(4096),
        rollback_evidence: z.object({ reference: StrictPlanRepoPathSchema, sha256: Sha256Schema }).strict().optional() }).strict(),
    z.object({ ...SessionEventBaseShape, ...RevisionBindingShape, type: z.literal('task.revision.promoted'),
        attempt: z.number().int().positive(), candidate_sha256: Sha256Schema, version_id: Sha256Schema,
        integrated_source_fingerprint: Sha256Schema, expected_sequence: z.number().int().nonnegative(),
        evidence: RevisionEvidenceSchema }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('review.execution.prepared'), task_id: TaskIdSchema.optional(),
        execution: ReviewExecutionSchema,
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('review.attested'), task_id: TaskIdSchema.optional(),
        attestation: ReviewAttestationSchema,
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.external.reserved'), task_id: TaskIdSchema,
        fingerprint: Sha256Schema }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.external.observed'), task_id: TaskIdSchema,
        fingerprint: Sha256Schema }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.execution.release_requested'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), reason: z.string().min(1).max(256) }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.execution.started'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), controller_pid: z.number().int().positive() }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.process.intent'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), process_id: TaskIdSchema }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.process.started'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), process_id: TaskIdSchema, pid: z.number().int().positive() }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.process.exited'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), process_id: TaskIdSchema, exit_code: z.number().int().nullable() }).strict(),
    // WAITING_RUNTIME (SPEC-SQUAD-P7 §6.1): the lease holder pauses for its
    // runtime's own usage limit without using a task attempt.
    z.object({ ...SessionEventBaseShape, type: z.literal('task.runtime.waiting'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), runtime: z.enum(['agy', 'codex', 'claude']),
        reason: z.enum(['rate_limited', 'auth_expired']), phase: z.string().min(1).max(64),
        wait_until: z.string().datetime() }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.runtime.resumed'), task_id: TaskIdSchema,
        lease_id: z.string().uuid() }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('task.lease.recovered'),
        task_id: TaskIdSchema,
        lease_id: z.string().uuid(),
        confirmed_dead_pids: z.array(z.number().int().positive()).min(0).max(100),
        recovery_kind: z.enum(['unexecuted', 'owner_dead', 'operation_settled', 'daemon_reclaimed']).optional(),
        operation_id: z.string().uuid().optional(),
        operation_outcome: z.enum(['completed', 'failed', 'cancelled']).optional(),
    }).strict().superRefine((event, ctx) => {
        // Historical events predate recovery_kind and remain readable only for
        // compatibility. New writers must select one exact evidence shape.
        if (event.recovery_kind === undefined) {
            if (event.operation_id !== undefined || event.operation_outcome !== undefined) {
                ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Legacy recovery cannot carry operation evidence' });
            }
            return;
        }
        if (event.recovery_kind === 'unexecuted') {
            if (event.confirmed_dead_pids.length !== 0) {
                ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['confirmed_dead_pids'], message: 'Unexecuted recovery cannot claim dead PIDs' });
            }
            if (event.operation_id !== undefined || event.operation_outcome !== undefined) {
                ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Unexecuted recovery cannot carry settled operation evidence' });
            }
        } else if (event.recovery_kind === 'owner_dead') {
            if (event.confirmed_dead_pids.length === 0) {
                ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['confirmed_dead_pids'], message: 'Owner-dead recovery requires correlated dead process evidence' });
            }
            if (event.operation_id !== undefined || event.operation_outcome !== undefined) {
                ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Owner-dead recovery cannot carry settled operation evidence' });
            }
        } else if (event.recovery_kind === 'daemon_reclaimed') {
            if (event.confirmed_dead_pids.length === 0) {
                ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['confirmed_dead_pids'], message: 'Daemon-reclaimed recovery requires correlated dead process evidence' });
            }
            if ((event.operation_id !== undefined && event.operation_outcome === undefined)
                || (event.operation_id === undefined && event.operation_outcome !== undefined)) {
                ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Daemon-reclaimed recovery operation evidence requires both operation_id and operation_outcome' });
            }
        } else if (event.operation_id === undefined || event.operation_outcome === undefined) {
            ctx.addIssue({ code: z.ZodIssueCode.custom, message: 'Operation-settled recovery requires operation_id and operation_outcome' });
        }
    }),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.dependencies.prepared'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), attempt: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
        receipt_sha256: Sha256Schema,
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.execution.outcome'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), attempt: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
        status: z.enum(['NEEDS_FIX', 'CONFLICT', 'FAILED']), code: z.string().regex(/^[A-Z0-9_]{1,128}$/),
        summary: z.string().min(1).max(2048),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.execution.outcome.recovered'), task_id: TaskIdSchema,
        previous_attempt: z.number().int().positive().max(Number.MAX_SAFE_INTEGER), previous_status: z.literal('FAILED'),
        previous_code: z.string().regex(/^[A-Z0-9_]{1,128}$/), previous_summary: z.string().min(1).max(2048),
        recovery_phase: z.enum(['scout', 'review']), recovery_error_code: z.literal('DUAL_DISCUSSION_FAILED'),
        recovered_at: z.string().datetime({ offset: true }),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.execution.finalization_failed'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), attempt: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
        controller_pid: z.number().int().positive(), status: z.literal('FAILED'),
        stage: z.enum(['unknown', 'post_worker_collection', 'outer_handoff']),
        code: z.string().regex(/^[A-Z0-9_]{1,128}$/), summary: z.string().min(1).max(2048),
        recovery: z.enum(['NONE', 'NEEDS_PROCESS_EVIDENCE', 'NEEDS_PROCESS_TREE_EVIDENCE']), settled: z.boolean(),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.recovery.policy'), task_id: TaskIdSchema,
        policy_version: z.literal(1), worker_limit: z.literal(2), harness_limit: z.number().int().min(0).max(100),
        total_limit: z.number().int().min(1).max(102),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.failure.classified'), task_id: TaskIdSchema,
        attempt: z.number().int().positive(), failure_sha256: Sha256Schema,
        category: z.enum(['worker', 'harness', 'unknown']),
        phase: z.enum(['worker_result', 'controller_qc', 'outer_handoff', 'post_worker_collection', 'worker_launch', 'lease_lost', 'unclassified']),
        harness_version: z.string().min(1).max(128), policy_version: z.literal(1),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.recovery.granted'), task_id: TaskIdSchema,
        grant_id: TaskIdSchema, attempt: z.number().int().positive(), failure_sha256: Sha256Schema, policy_version: z.literal(1),
    }).strict(),
    // SPEC-UI-MODELS §4 (M3): a person changed a role's model or effort; it governs
    // from this attempt or review on. A worker change carries the capability
    // reprobed for the new model, which replaces the one proven before.
    z.object({ ...SessionEventBaseShape, type: z.literal('binding.change.applied'), change_id: z.string().uuid(),
        role: z.string().regex(/^(reviewer|worker-[1-9][0-9]?)$/),
        from: z.object({ model: z.string().min(1).max(128), effort: z.string().regex(/^[a-z]{1,16}$/).optional() }).strict(),
        model: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._:[\]-]{0,127}$/), effort: z.string().regex(/^[a-z]{1,16}$/).optional(),
        task_id: TaskIdSchema, attempt: z.number().int().positive().optional(),
        capability_key: z.string().regex(/^(primary|worker-[1-9][0-9]?)$/).optional(),
        capability: z.object({ runtime: z.string().regex(/^[a-z][a-z0-9-]{0,31}$/), version: z.string().min(1).max(128),
            model: z.string().min(1).max(128) }).strict().optional(),
    }).strict().superRefine((value, ctx) => {
        if (value.role.startsWith('worker-') && (!value.capability || !value.capability_key || value.capability.model !== value.model)) {
            ctx.addIssue({ code: 'custom', path: ['capability'], message: 'a worker change carries the capability proven for its model' });
        }
    }),
    // O8: a person reopens a failed task for one more correction and a fresh budget series.
    z.object({ ...SessionEventBaseShape, type: z.literal('task.recovery.reopened'), task_id: TaskIdSchema,
        base_attempt: z.number().int().positive(), reason: z.string().min(1).max(2048).refine((body) => body.trim().length > 0),
        approved_by: z.literal('user'),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.correction.requested'), task_id: TaskIdSchema,
        request_id: TaskIdSchema, previous_attempt: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
        attempt: z.number().int().min(2).max(Number.MAX_SAFE_INTEGER), previous_binding_sha256: Sha256Schema.nullable(),
        reason: z.string().min(1).max(2048).refine((body) => body.trim().length > 0),
        budget_class: z.enum(['worker', 'harness', 'user']).optional(), failure_sha256: Sha256Schema.optional(),
        grant_id: TaskIdSchema.optional(), policy_version: z.literal(1).optional(),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.handoff.rejected'), task_id: TaskIdSchema,
        request_id: TaskIdSchema, request_sha256: Sha256Schema,
        attempt: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER), binding_sha256: Sha256Schema,
        handoff_sha256: Sha256Schema, result_sha256: Sha256Schema,
        findings: TaskHandoffRejectionFindingsSchema,
    }).strict(),
    // Independent reviewer QC (SPEC-SQUAD-P5 §2.4): one review per released isolated attempt.
    z.object({ ...SessionEventBaseShape, type: z.literal('qc.review.started'), task_id: TaskIdSchema,
        attempt: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER), runtime: z.enum(['codex', 'agy', 'claude']),
        model: z.string().min(1).max(128), input_sha256: Sha256Schema,
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('qc.review.completed'), task_id: TaskIdSchema,
        attempt: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER), verdict: z.enum(['APPROVE', 'NEEDS_FIX', 'REJECT']),
        verdict_sha256: Sha256Schema, findings_count: z.number().int().min(0).max(10_000),
        usage: UsageSchema.optional(),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('qc.review.failed'), task_id: TaskIdSchema,
        attempt: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER), code: z.string().regex(/^[A-Z][A-Z0-9_]{0,63}$/),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.context.dispatch.claimed'), task_id: TaskIdSchema,
        execution_id: z.string().uuid(), controller_pid: z.number().int().positive(), attempt: z.number().int().positive(),
        reply_ids: z.array(TaskIdSchema).min(1).max(100),
    }).strict(),
    z.object({ ...SessionEventBaseShape, type: z.literal('task.context.dispatch.settled'), task_id: TaskIdSchema,
        execution_id: z.string().uuid(), status: z.enum(['completed', 'waiting_context', 'failed', 'verified', 'abandoned']),
    }).strict(),
    z.object({
        ...SessionEventBaseShape, type: z.literal('task.questions'), task_id: TaskIdSchema, lease_id: z.string().uuid(),
        questions: z.array(z.object({ message_id: TaskIdSchema, body: z.string().min(1).max(4096).refine((body) => body.trim().length > 0) }).strict()).min(1).max(20),
    }).strict(),
    z.object({
        ...SessionEventBaseShape, type: z.literal('task.message'), task_id: TaskIdSchema,
        context_scope: z.object({ contract_sha256: Sha256Schema, disposition: z.enum(['within_contract', 'amendment_required']) }).strict().optional(),
        message_id: TaskIdSchema, kind: z.enum(['question', 'reply']),
        body: z.string().min(1).max(4096).refine((body) => body.trim().length > 0), reply_to: TaskIdSchema.optional(), lease_id: z.string().uuid().optional(),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('task.workspace.prepared'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), attempt: z.number().int().positive(),
        reference: z.object({
            bindingPath: StrictPlanRepoPathSchema, bindingSha256: Sha256Schema,
            workerBaselineSha256: Sha256Schema, workerContractSha256: Sha256Schema,
            workerDependencies: z.object({ mode: z.literal('npm-ci'), receiptPath: z.literal('dependency-setup.json'),
                receiptSha256: Sha256Schema }).strict().optional(),
        }).strict(),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('task.workspace.handoff'), task_id: TaskIdSchema,
        lease_id: z.string().uuid(), attempt: z.number().int().positive(),
        handoff_path: StrictPlanRepoPathSchema, handoff_sha256: Sha256Schema, result_sha256: Sha256Schema,
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('session.created'),
        state: z.literal('DISCOVERED'),
        workspace_root: RepoPathSchema,
        mode: z.literal('auto'),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('capability.result'),
        from_state: z.literal('DISCOVERED'),
        status: GateStatusSchema,
        checks: z.array(z.object({
            name: z.string().min(1),
            status: GateStatusSchema,
            reason: z.string().optional(),
        }).strict()).min(1),
        details: z.record(z.string(), z.unknown()).optional(),
        to_state: z.enum(['CAPABILITY_SAFE', 'BLOCKED']),
    }).strict().superRefine((val, ctx) => {
        if (val.status === 'PASSED' && val.to_state !== 'CAPABILITY_SAFE') {
            ctx.addIssue({
                code: z.ZodIssueCode.custom,
                message: "status 'PASSED' requires to_state 'CAPABILITY_SAFE'",
                path: ['to_state'],
            });
        } else if (val.status !== 'PASSED' && val.to_state !== 'BLOCKED') {
            ctx.addIssue({
                code: z.ZodIssueCode.custom,
                message: `status '${val.status}' requires to_state 'BLOCKED'`,
                path: ['to_state'],
            });
        }
    }),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('plan.registered'),
        plan_schema_version: z.union([z.literal(1), z.literal(2)]).optional(),
        coverage: CoverageBindingSchema.optional(),
        from_state: z.literal('INTERVIEWING'),
        to_state: z.literal('PLANNED'),
        plan_path: RepoPathSchema,
        plan_sha256: Sha256Schema,
        total_tasks: z.number().int().positive(),
        acceptance_policy: AcceptancePolicySchema.optional(),
        acceptance_policy_sha256: Sha256Schema.optional(),
        tasks: z.array(z.object({
            task_id: TaskIdSchema,
            decision_ids: z.array(DecisionIdSchema).optional(),
            title: z.string().min(1),
            owner: z.enum(['codex', 'agy']),
            allowed_files: z.array(RepoPathSchema),
            generated_outputs: z.array(RepoPathSchema).max(100).optional(),
            goal: z.string().min(1).optional(),
            model: z.string().min(1).max(128).optional(),
            effort: z.string().min(1).max(128).optional(),
            worker: WorkerIdSchema.optional(),
            execution_mode: z.enum(['shared', 'isolated']).optional(),
            dependency_mode: z.enum(['none', 'npm-ci']).optional(),
            depends_on: z.array(TaskIdSchema).max(100).optional(),
            context_files: z.array(StrictPlanRepoPathSchema).max(100).optional(),
            external_operations: z.array(ExternalOperationSchema).max(20).optional(),
            category: z.string().min(1).optional(),
            complexity: z.string().min(1).optional(),
            risk: z.string().min(1).optional(),
            deny_patterns: z.array(z.string().min(1)).optional(),
            validation_commands: z.array(ValidationCommandSchema).optional(),
            behavior_commands: z.array(ValidationCommandSchema).max(50).optional(),
            qc_evidence: BehaviorEvidenceMappingSchema.optional(),
        }).strict()).min(1),
    }).strict().refine((val) => val.tasks.every((task) => (task.external_operations || []).every((grant) =>
        exactExternalOperation({ ...task, state: 'ROUTED' }, grant.tool_name, grant.tool_input))), 'Invalid external task grant')
        .refine((val) => val.tasks.length === val.total_tasks, {
        message: 'tasks count must match total_tasks',
        path: ['tasks'],
    }),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('task.routed'),
        task_id: TaskIdSchema,
        owner: z.enum(['codex', 'agy']),
        authority_state: z.literal('ROUTED'),
        model: z.string().min(1).nullable().optional(),
        effort: z.string().min(1).nullable().optional(),
        token_budget: z.number().int().positive().nullable().optional(),
        allowed_files: z.array(RepoPathSchema),
        reason: z.string().min(1),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('lease.acquired'),
        lease_id: z.string().uuid(),
        task_id: TaskIdSchema,
        owner: z.enum(['codex', 'agy']),
        acquired_at: z.string().datetime({ offset: true }),
        expires_at: z.string().datetime({ offset: true }),
        ttl_ms: z.number().int().positive(),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('lease.renewed'),
        lease_id: z.string().uuid(),
        task_id: TaskIdSchema,
        renewed_at: z.string().datetime({ offset: true }),
        expires_at: z.string().datetime({ offset: true }),
        ttl_ms: z.number().int().positive(),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('lease.released'),
        lease_id: z.string().uuid(),
        task_id: TaskIdSchema,
        released_at: z.string().datetime({ offset: true }),
        reason: z.string().min(1),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('gate.result'),
        gate_id: z.string().min(1),
        status: GateStatusSchema,
        cycle_index: z.number().int().positive().optional(),
        task_id: TaskIdSchema.optional(),
        details: z.record(z.string(), z.unknown()).optional(),
        evidence_sha256: Sha256Schema,
        reason: z.string().min(1),
    }).strict(),
    // Human approval gates (SPEC-SQUAD-P3 §5). `digest` binds the decision to the
    // exact content shown; new content means a new request. Only a person
    // approves: there is no MCP tool for it and the CLI needs a TTY.
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('gate.requested'),
        gate_id: ApprovalGateIdSchema,
        phase: ApprovalPhaseSchema,
        task_id: TaskIdSchema.optional(),
        digest: Sha256Schema,
        summary: z.string().min(1).max(512),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('gate.approved'),
        gate_id: ApprovalGateIdSchema,
        // A person on a TTY; AUTO for an auto_ok gate (D8); or the in-process test seam.
        actor: z.enum(['human', 'auto', 'test']),
        via: z.enum(['cli-tty', 'pipeline-auto', 'test-harness']),
        digest: Sha256Schema,
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('gate.rejected'),
        gate_id: ApprovalGateIdSchema,
        actor: z.literal('human'),
        via: z.literal('cli-tty'),
        digest: Sha256Schema,
        reason: z.string().min(1).max(1024),
    }).strict(),
    // User messages from `omni ui` (SPEC-SQUAD-P6 §4). A person posts; each role
    // takes what is addressed to it on its next turn. A message never widens a
    // role's permissions or a task's allowed_files.
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('user.message.posted'),
        message_id: z.string().uuid(),
        to: MessageRecipientSchema,
        body: z.string().min(1).max(8192),
        body_sha256: Sha256Schema,
        actor: z.literal('human'),
        via: z.enum(['ui', 'cli', 'test-harness']),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('user.message.delivered'),
        message_id: z.string().uuid(),
        recipient: MessageRoleSchema,
        via: z.enum(['mcp', 'hook', 'worker-turn', 'reviewer-turn', 'test-harness']),
        task_id: TaskIdSchema.optional(),
        attempt: z.number().int().positive().optional(),
        phase: z.string().min(1).max(32).optional(),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('quality.generation.invalidated'),
        previous_fingerprint: Sha256Schema,
        new_fingerprint: Sha256Schema,
        reason: z.string().min(1).max(2048),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('quality.execution.attested'),
        execution_id: Sha256Schema,
        artifact_sha256: Sha256Schema,
        policy_sha256: Sha256Schema,
        diff_fingerprint: Sha256Schema,
        cycle_index: z.union([z.literal(1), z.literal(2), z.literal(3)]),
        attempt: z.number().int().min(1).max(3),
        total_tasks: z.number().int().min(1).max(1024),
        completed_task_ids: z.array(TaskIdSchema).min(1).max(1024)
            .refine((ids) => new Set(ids).size === ids.length, 'completed_task_ids must be unique'),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('task.completed'),
        task_id: TaskIdSchema,
        owner: z.enum(['codex', 'agy']),
        authority_state: z.literal('TASK_VERIFIED'),
        modified_files: z.array(RepoPathSchema),
        diff_fingerprint: Sha256Schema,
        verdict: z.literal('SUCCESS'),
        verified_by: z.literal('codex'),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('session.verified'),
        from_state: z.literal('ACCEPTANCE'),
        to_state: z.literal('VERIFIED'),
        receipt_sha256: Sha256Schema,
        completed_tasks: z.array(TaskIdSchema).min(1),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('session.blocked'),
        from_state: z.enum([
            'DISCOVERED', 'CAPABILITY_SAFE', 'INTERVIEWING', 'PLANNED',
            'EXECUTING', 'ACCEPTANCE',
        ]),
        to_state: z.literal('BLOCKED'),
        reason: z.string().min(1),
        blocker_code: z.string().min(1),
    }).strict(),
    // A person (never the orchestrator) lifts a block taken during execution, as
    // Orca lets only explicit human resolution unblock (omni-p8-test LANDING-4).
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('session.unblocked'),
        from_state: z.literal('BLOCKED'),
        to_state: z.literal('EXECUTING'),
        blocker_code: z.string().min(1),
        reason: z.string().min(1).max(2048),
        approved_by: z.literal('user'),
    }).strict(),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('baseline.promoted'),
        from_baseline: z.object({ kind: z.literal('snapshot'), id: Sha256Schema }).strict(),
        to_baseline: z.object({ kind: z.literal('git'), id: GitObjectIdSchema }).strict(),
    }).strict(),
    // Current events require the full provenance block. The compatibility
    // envelope is exact and contains no current security fields.
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('acceptance.correction.started'),
        correction_id: z.string().uuid(), task_id: TaskIdSchema,
        attempt: z.number().int().min(1).max(3),
        allowed_files: z.array(RepoPathSchema).min(1).max(10),
        reason: z.string().min(1).max(2048),
        validation_commands: z.array(ValidationCommandSchema).min(1).max(50).optional(),
        expected_sequence: z.number().int().nonnegative().optional(), start_fingerprint: Sha256Schema.optional(),
        start_state_sha256: Sha256Schema.optional(), start_files: z.array(RepoPathSchema).optional(),
        start_state_entries: z.record(z.string(), z.object({ sha256: Sha256Schema, mode: z.number().int().nonnegative() }).nullable()).optional(),
        failure_check_id: z.string().min(1).max(128).optional(), failure_sequence: z.number().int().positive().optional(),
        failure_evidence_sha256: Sha256Schema.optional(), failure_result_sha256: Sha256Schema.optional(),
    }).strict().superRefine((event, ctx) => {
        const fields = ['validation_commands', 'expected_sequence', 'start_fingerprint', 'start_state_sha256',
            'start_files', 'start_state_entries', 'failure_check_id', 'failure_sequence',
            'failure_evidence_sha256', 'failure_result_sha256'];
        const present = fields.filter((field) => event[field] !== undefined);
        if (present.length === 0) return; // exact round-1 envelope
        if (present.length !== fields.length) {
            for (const field of fields.filter((field) => event[field] === undefined)) {
                ctx.addIssue({ code: z.ZodIssueCode.custom, path: [field], message: 'current correction provenance field is required' });
            }
        }
    }),
    z.object({
        ...SessionEventBaseShape,
        type: z.literal('acceptance.correction.completed'),
        correction_id: z.string().uuid(),
        task_id: TaskIdSchema,
        attempt: z.number().int().min(1).max(3),
        status: z.enum(['PASSED', 'FAILED']),
        diff_fingerprint: Sha256Schema,
        summary: z.string().min(1).max(2048),
    }).strict(),
]);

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
    modified_files: z.array(RepoPathSchema),
}).strict();

const QualityGateResultSchema = z.object({
    id: z.string().min(1).max(128),
    required: z.boolean(),
    status: GateStatusSchema,
    reason: z.string().max(256).optional(),
}).strict();

const QualityCommandRecordSchema = z.object({
    command: z.string().min(1).max(256),
    exit_code: z.number().int(),
    duration_ms: z.number().int().min(0),
}).strict();

const QualityProvenanceSchema = z.object({
    execution_id: Sha256Schema,
    input_fingerprint: Sha256Schema,
    mode: z.literal('fresh'),
}).strict();

const QualityEvidenceSchema = z.object({
    cycle_index: z.union([z.literal(1), z.literal(2), z.literal(3)]),
    attempt: z.number().int().min(1).max(3),
    total_tasks: z.number().int().min(1).max(1024),
    completed_task_ids: z.array(TaskIdSchema).min(1).max(1024),
    plan_revision: z.number().int().positive().max(100000),
    diff_fingerprint: Sha256Schema,
    gate_results: z.array(QualityGateResultSchema).min(1).max(100),
    commands: z.array(QualityCommandRecordSchema).min(1).max(50),
    evidence_sha256: Sha256Schema,
    provenance: QualityProvenanceSchema,
}).strict().superRefine((evidence, ctx) => {
    if (evidence.provenance.input_fingerprint !== evidence.diff_fingerprint) {
        ctx.addIssue({
            code: z.ZodIssueCode.custom,
            path: ['provenance', 'input_fingerprint'],
            message: 'must match diff_fingerprint',
        });
    }
});

const QualityExecutionCommandSchema = z.object({
    id: z.string().min(1).max(128),
    name: z.string().min(1).max(256),
    program: z.string().min(1).max(128).refine((value) => !value.includes('\0'), 'must not contain NUL'),
    args: z.array(z.string().max(256).refine((value) => !value.includes('\0'), 'must not contain NUL')).max(100),
    cwd: z.string().min(1).max(512).refine((value) => !value.includes('\0'), 'must not contain NUL'),
    command: z.string().min(1).max(256),
    exit_code: z.number().int(),
    duration_ms: z.number().int().min(0),
    started_at: z.string().datetime({ offset: true }),
    ended_at: z.string().datetime({ offset: true }),
    failure: z.enum(['timeout', 'signal', 'spawn-error', 'unavailable', 'nonzero']).nullable(),
    signal: z.string().min(1).max(64).nullable(),
    stdout_sha256: Sha256Schema,
    stderr_sha256: Sha256Schema,
    output_sha256: Sha256Schema,
    output_summary: z.string().max(4096),
}).strict().superRefine((record, ctx) => {
    if (Date.parse(record.ended_at) < Date.parse(record.started_at)) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['ended_at'], message: 'must not precede started_at' });
    }
});

const QualityExecutionArtifactSchema = z.object({
    schema_version: z.literal(1),
    kind: z.literal('dual.quality.execution'),
    origin: z.literal('omni-dual-quality-runner'),
    session_id: z.string().uuid(),
    workspace_id: Sha256Schema,
    baseline: BaselineIdentitySchema,
    plan_revision: z.number().int().positive().max(100000),
    policy_sha256: Sha256Schema,
    diff_fingerprint: Sha256Schema,
    cycle_index: z.union([z.literal(1), z.literal(2), z.literal(3)]),
    attempt: z.number().int().min(1).max(3),
    execution_id: Sha256Schema,
    total_tasks: z.number().int().min(1).max(1024),
    completed_task_ids: z.array(TaskIdSchema).min(1).max(1024)
        .refine((ids) => new Set(ids).size === ids.length, 'completed_task_ids must be unique'),
    started_at: z.string().datetime({ offset: true }),
    ended_at: z.string().datetime({ offset: true }),
    duration_ms: z.number().int().min(0),
    runner: z.object({
        implementation: z.literal('omni-dual-quality-runner'),
        implementation_version: z.literal(1),
        node_version: z.string().min(1).max(64),
        platform: z.string().min(1).max(64),
        arch: z.string().min(1).max(64),
        kit_version: z.string().min(1).max(64).nullable(),
    }).strict(),
    dependencies: z.object({
        package_json_sha256: Sha256Schema.nullable(),
        lockfiles: z.array(z.object({
            path: StrictPlanRepoPathSchema,
            sha256: Sha256Schema,
        }).strict()).max(5),
    }).strict(),
    commands: z.array(QualityExecutionCommandSchema).min(1).max(50),
    gate_results: z.array(QualityGateResultSchema).min(1).max(100),
}).strict().superRefine((artifact, ctx) => {
    if (Date.parse(artifact.ended_at) < Date.parse(artifact.started_at)) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['ended_at'], message: 'must not precede started_at' });
    }
});

const UiRequirementSchema = z.object({
    gate_id: z.string().min(1).max(128),
    required: z.boolean(),
    viewport_widths: z.array(z.number().int().min(240).max(4096)).min(1).max(10),
    reduced_motion_required: z.literal(true),
}).strict();

const UiViewportRecordSchema = z.object({
    width: z.number().int().min(240).max(4096),
    passed: z.boolean(),
    horizontal_overflow: z.boolean(),
}).strict();

const UiReducedMotionRecordSchema = z.object({
    tested: z.boolean(),
    passed: z.boolean(),
}).strict();

const UiEvidenceRecordSchema = z.object({
    runtime_status: z.enum(['AVAILABLE', 'UNAVAILABLE', 'BLOCKED']),
    evidence_sha256: Sha256Schema,
    policy_sha256: Sha256Schema,
    source_fingerprint: Sha256Schema,
    requested_viewports: z.array(z.number().int().min(240).max(4096)).min(1).max(10)
        .refine((widths) => new Set(widths).size === widths.length, 'requested_viewports must be unique'),
    artifact_hashes: z.array(Sha256Schema).max(50)
        .refine((hashes) => new Set(hashes).size === hashes.length, 'artifact_hashes must be unique'),
    viewports: z.array(UiViewportRecordSchema).max(10).optional(),
    reduced_motion: UiReducedMotionRecordSchema.optional(),
    reason: z.string().min(1).max(256).optional(),
}).strict().superRefine((evidence, ctx) => {
    if (evidence.runtime_status === 'AVAILABLE' && evidence.artifact_hashes.length === 0) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['artifact_hashes'], message: 'available UI evidence requires artifact hashes' });
    }
});

const UiEvidenceSchema = z.object({
    requirement: UiRequirementSchema,
    evidence: UiEvidenceRecordSchema,
}).strict().superRefine((payload, ctx) => {
    if (JSON.stringify(payload.requirement.viewport_widths) !== JSON.stringify(payload.evidence.requested_viewports)) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ['evidence', 'requested_viewports'], message: 'must match requirement viewport_widths' });
    }
});

class DualContractError extends Error {
    constructor(label, issues) {
        const summary = issues
            .map((issue) => {
                const location = issue.path.length > 0 ? issue.path.join('.') : '<root>';
                return `${location}: ${issue.message}`;
            })
            .join('; ');
        super(`Invalid ${label} contract: ${summary}`);
        this.name = 'DualContractError';
        this.code = 'DUAL_CONTRACT_INVALID';
        this.label = label;
    }
}

function parseContract(schema, value, label = 'value') {
    let sanitized = value;
    if (value && typeof value === 'object' && !Array.isArray(value)) {
        const { toolAction, toolSummary, ...rest } = value;
        sanitized = rest;
    }
    const result = schema.safeParse(sanitized);
    if (!result.success) {
        throw new DualContractError(label, result.error.issues);
    }
    return result.data;
}

function normalizeBaselineCorrelation(value) {
    if (typeof value === 'string') {
        return parseContract(
            BaselineIdentitySchema,
            { kind: 'git', id: value },
            'baseline correlation'
        );
    }
    if (!value || typeof value !== 'object') {
        throw new DualContractError('baseline correlation', [{ path: [], message: 'Expected object' }]);
    }
    const hasBaseline = value.expected_baseline !== undefined;
    const hasBaseCommit = value.expected_base_commit !== undefined;

    if (hasBaseline && hasBaseCommit) {
        throw new DualContractError('baseline correlation', [
            { path: [], message: 'Cannot specify both expected_baseline and expected_base_commit' },
        ]);
    }
    if (hasBaseline) {
        return parseContract(BaselineIdentitySchema, value.expected_baseline, 'baseline correlation');
    }
    if (hasBaseCommit) {
        return parseContract(
            BaselineIdentitySchema,
            { kind: 'git', id: value.expected_base_commit },
            'baseline correlation'
        );
    }
    if (value.kind && value.id) {
        return parseContract(BaselineIdentitySchema, value, 'baseline correlation');
    }
    throw new DualContractError('baseline correlation', [
        { path: [], message: 'Missing expected_baseline or expected_base_commit' },
    ]);
}

function emitBaselineCorrelation(baseline) {
    const normalized = normalizeBaselineCorrelation(baseline);
    if (normalized.kind === 'git') {
        return { expected_base_commit: normalized.id };
    }
    if (normalized.kind === 'snapshot') {
        return { expected_baseline: { kind: 'snapshot', id: normalized.id } };
    }
    throw new DualContractError('baseline correlation', [
        { path: [], message: `Unknown baseline kind: ${normalized.kind}` },
    ]);
}

function toDraft7Schema(schema, id, options) {
    let raw = z.toJSONSchema(schema, { target: 'draft-7' });
    if (options) {
        const { schemaVersion, baselineKind } = options;
        const branch = raw.anyOf?.find(candidate =>
            candidate.properties?.schema_version?.const === schemaVersion
            && (baselineKind === 'snapshot'
                ? Boolean(candidate.properties.expected_baseline)
                : baselineKind === 'git' && Boolean(candidate.properties.expected_base_commit)));
        if (!branch) throw new TypeError('No schema branch matches schemaVersion and baselineKind');
        raw = { $schema: raw.$schema, ...branch };
        raw.properties.toolAction = { type: 'string' };
        raw.properties.toolSummary = { type: 'string' };
    }
    // AGY requires an explicit object root even for unions of strict objects.
    if (raw.type === undefined
        && Array.isArray(raw.anyOf)
        && raw.anyOf.length > 0
        && raw.anyOf.every(branch => branch && branch.type === 'object')) {
        raw.type = 'object';
    }
    if (raw.anyOf && Array.isArray(raw.anyOf)) {
        for (const branch of raw.anyOf) {
            if (branch.properties) {
                branch.properties.toolAction = { type: 'string' };
                branch.properties.toolSummary = { type: 'string' };
            }
        }
    }
    return {
        $id: id,
        ...raw,
    };
}

const REQUIRED_PHASE_TRANSITIONS = [
    { phase: 'preflight', from: 'NEW', to: 'PREFLIGHT_SAFE' },
    { phase: 'scout', from: 'PREFLIGHT_SAFE', to: 'SCOUT_VALID' },
    { phase: 'spec', from: 'SCOUT_VALID', to: 'SPEC_VALID' },
    { phase: 'route', from: 'SPEC_VALID', to: 'ROUTED' },
    { phase: 'implement', from: 'ROUTED', to: 'IMPLEMENT_VALID' },
    { phase: 'scope', from: 'IMPLEMENT_VALID', to: 'SCOPE_VALID' },
    { phase: 'review', from: 'SCOPE_VALID', to: 'REVIEW_VALID' },
];

const PHASE_ARTIFACT_MAPPING = Object.freeze({
    preflight: Object.freeze([]),
    scout: Object.freeze(['context.json']),
    spec: Object.freeze(['spec.json']),
    route: Object.freeze(['route.json']),
    implement: Object.freeze(['evidence.json']),
    scope: Object.freeze([]),
    review: Object.freeze(['review.json']),
});

function validateEventSequence(events, taskId, expectedBaselineOrCommit) {
    if (!Array.isArray(events) || events.length === 0) {
        throw new Error('Event log is empty');
    }

    const expectedBaseline = normalizeBaselineCorrelation(
        typeof expectedBaselineOrCommit === 'string'
            ? { expected_base_commit: expectedBaselineOrCommit }
            : expectedBaselineOrCommit
    );

    let expectedSeq = 1;
    let currentPhaseIndex = 0;
    let activePhase = null;
    let terminalHandoffSeen = false;
    const completedPhases = new Set();
    const lastAttemptPerPhase = new Map();
    let lastPhaseFailed = null;

    for (let i = 0; i < events.length; i++) {
        const ev = events[i];
        if (!ev || typeof ev !== 'object') {
            throw new Error(`Invalid event record at index ${i}`);
        }

        // 1. Schema check
        parseContract(EventSchema, ev, `event[${i}]`);

        // 2. Exact task and baseline correlation
        if (ev.task_id !== taskId) {
            throw new Error(`Event task_id mismatch at sequence ${ev.sequence} (${ev.task_id} !== ${taskId})`);
        }
        const evBaseline = normalizeBaselineCorrelation(ev);
        if (evBaseline.kind !== expectedBaseline.kind || evBaseline.id !== expectedBaseline.id) {
            throw new Error(`Event baseline mismatch at sequence ${ev.sequence} (${JSON.stringify(evBaseline)} !== ${JSON.stringify(expectedBaseline)})`);
        }

        // 3. Contiguous sequence check
        if (ev.sequence !== expectedSeq) {
            throw new Error(`Event sequence mismatch at index ${i}: expected ${expectedSeq}, got ${ev.sequence}`);
        }
        expectedSeq++;

        // 4. Check events after terminal handoff
        if (terminalHandoffSeen) {
            throw new Error(`Event occurred after terminal handoff at sequence ${ev.sequence}`);
        }

        // 5. First event must be transaction.created with state NEW
        if (i === 0) {
            if (ev.type !== 'transaction.created' || ev.state !== 'NEW') {
                throw new Error(`First event must be transaction.created with state NEW, got ${ev.type}`);
            }
            continue;
        }

        if (ev.type === 'transaction.created') {
            throw new Error(`Duplicate transaction.created event at sequence ${ev.sequence}`);
        }

        if (ev.type === 'phase.started') {
            if (activePhase !== null) {
                throw new Error(`phase.started at sequence ${ev.sequence} while phase ${activePhase.phase} attempt ${activePhase.attempt} is still active`);
            }
            if (currentPhaseIndex >= REQUIRED_PHASE_TRANSITIONS.length) {
                throw new Error(`Unexpected phase.started for ${ev.phase} after all phases completed at sequence ${ev.sequence}`);
            }
            const expectedPhase = REQUIRED_PHASE_TRANSITIONS[currentPhaseIndex].phase;
            if (ev.phase !== expectedPhase) {
                throw new Error(`Unexpected phase.started: expected ${expectedPhase}, got ${ev.phase} at sequence ${ev.sequence}`);
            }
            if (completedPhases.has(ev.phase)) {
                throw new Error(`phase ${ev.phase} is already completed at sequence ${ev.sequence}`);
            }
            if (!lastAttemptPerPhase.has(ev.phase)) {
                if (ev.attempt !== 1) {
                    throw new Error(`First attempt for phase ${ev.phase} must be 1, got ${ev.attempt} at sequence ${ev.sequence}`);
                }
            } else {
                if (!lastPhaseFailed || lastPhaseFailed.phase !== ev.phase) {
                    throw new Error(`phase.started retry for ${ev.phase} without prior phase.failed at sequence ${ev.sequence}`);
                }
                if (lastPhaseFailed.retryable !== true) {
                    throw new Error(`Cannot retry phase ${ev.phase} after non-retryable failure at sequence ${ev.sequence}`);
                }
                const expectedAttempt = lastPhaseFailed.attempt + 1;
                if (ev.attempt !== expectedAttempt) {
                    throw new Error(`Expected attempt ${expectedAttempt} for retried phase ${ev.phase}, got ${ev.attempt} at sequence ${ev.sequence}`);
                }
            }
            lastAttemptPerPhase.set(ev.phase, ev.attempt);
            lastPhaseFailed = null;
            activePhase = { phase: ev.phase, attempt: ev.attempt };
            continue;
        }

        if (ev.type === 'phase.failed') {
            if (!activePhase || activePhase.phase !== ev.phase || activePhase.attempt !== ev.attempt) {
                throw new Error(`phase.failed at sequence ${ev.sequence} without matching phase.started (expected ${activePhase ? `${activePhase.phase}.${activePhase.attempt}` : 'none'}, got ${ev.phase}.${ev.attempt})`);
            }
            lastPhaseFailed = { phase: ev.phase, attempt: ev.attempt, retryable: ev.retryable === true };
            activePhase = null;
            continue;
        }

        if (ev.type === 'phase.completed') {
            if (!activePhase || activePhase.phase !== ev.phase || activePhase.attempt !== ev.attempt) {
                throw new Error(`phase.completed at sequence ${ev.sequence} without matching phase.started (expected ${activePhase ? `${activePhase.phase}.${activePhase.attempt}` : 'none'}, got ${ev.phase}.${ev.attempt})`);
            }
            const expectedTrans = REQUIRED_PHASE_TRANSITIONS[currentPhaseIndex];
            if (ev.from_state !== expectedTrans.from || ev.to_state !== expectedTrans.to) {
                throw new Error(`Invalid state transition for ${ev.phase} at sequence ${ev.sequence}: ${ev.from_state} -> ${ev.to_state}, expected ${expectedTrans.from} -> ${expectedTrans.to}`);
            }
            completedPhases.add(ev.phase);
            lastPhaseFailed = null;
            activePhase = null;
            currentPhaseIndex++;
            continue;
        }

        if (ev.type === 'handoff.completed') {
            if (activePhase !== null) {
                throw new Error(`handoff.completed at sequence ${ev.sequence} while phase ${activePhase.phase} is still active`);
            }
            if (currentPhaseIndex !== REQUIRED_PHASE_TRANSITIONS.length) {
                throw new Error(`handoff.completed at sequence ${ev.sequence} before all required phases completed (completed ${currentPhaseIndex}/${REQUIRED_PHASE_TRANSITIONS.length})`);
            }
            if (ev.owner !== 'codex' || ev.from_state !== 'REVIEW_VALID' || ev.to_state !== 'CODEX_QC' || ev.reason !== 'final_qc') {
                throw new Error(`Invalid terminal handoff event at sequence ${ev.sequence}: expected owner: codex, REVIEW_VALID -> CODEX_QC, reason: final_qc; got owner: ${ev.owner}, ${ev.from_state} -> ${ev.to_state}, reason: ${ev.reason}`);
            }
            terminalHandoffSeen = true;
            continue;
        }
    }

    if (activePhase !== null) {
        throw new Error(`Event sequence ended with unclosed phase ${activePhase.phase} attempt ${activePhase.attempt}`);
    }
    if (!terminalHandoffSeen) {
        throw new Error('Event sequence missing final handoff.completed event');
    }
    if (currentPhaseIndex !== REQUIRED_PHASE_TRANSITIONS.length) {
        throw new Error(`Event log missing required successful phase transitions: completed ${currentPhaseIndex} of ${REQUIRED_PHASE_TRANSITIONS.length}`);
    }
}

function validatePhaseArtifactHashes(taskRunDir, events) {
    if (!fs.existsSync(taskRunDir)) {
        throw new Error(`Run directory not found: ${taskRunDir}`);
    }
    if (!Array.isArray(events)) {
        throw new Error('Events must be an array');
    }

    for (const ev of events) {
        if (!ev || ev.type !== 'phase.completed') continue;
        const expectedFiles = PHASE_ARTIFACT_MAPPING[ev.phase];
        if (!expectedFiles) {
            throw new Error(`Unknown phase in event: ${ev.phase}`);
        }
        const actualHashes = ev.artifact_hashes || {};
        const actualKeys = Object.keys(actualHashes).sort();
        const expectedKeys = [...expectedFiles].sort();

        if (actualKeys.length !== expectedKeys.length || !actualKeys.every((k, i) => k === expectedKeys[i])) {
            throw new Error(`artifact_hashes for phase ${ev.phase} mismatch: expected [${expectedKeys.join(', ')}], got [${actualKeys.join(', ')}]`);
        }

        for (const filename of expectedFiles) {
            const expectedSha = actualHashes[filename];
            const filePath = path.join(taskRunDir, filename);
            if (!fs.existsSync(filePath)) {
                throw new Error(`Required artifact file ${filename} missing from ${taskRunDir}`);
            }
            const content = fs.readFileSync(filePath);
            const actualSha = crypto.createHash('sha256').update(content).digest('hex');
            if (actualSha !== expectedSha) {
                throw new Error(`Artifact hash mismatch for ${filename}: event hash ${expectedSha} !== disk hash ${actualSha}`);
            }
        }
    }
}

const ValidatorRecordStartedSchema = z.object({
    schema_version: z.literal(1),
    type: z.literal('started'),
    run_id: z.string().uuid(),
    session_id: z.string().min(1),
    workspace_id: z.string().min(1),
    plan_revision: z.number().int().positive(),
    baseline_id: z.string().min(1),
    baseline_kind: z.string().min(1),
    source_fingerprint: Sha256Schema,
    purpose: z.enum(['quality', 'acceptance-correction', 'correction']),
    command_policy_digest: Sha256Schema,
    cycle: z.number().int().positive().optional(),
    attempt: z.number().int().positive().optional(),
    correction_id: z.string().min(1).optional(),
    timestamp: z.string().datetime({ offset: true }),
}).strict();

const ValidatorRecordSettledSchema = z.object({
    schema_version: z.literal(1),
    type: z.literal('settled'),
    run_id: z.string().uuid(),
    session_id: z.string().min(1),
    workspace_id: z.string().min(1),
    plan_revision: z.number().int().positive(),
    baseline_id: z.string().min(1),
    baseline_kind: z.string().min(1),
    source_fingerprint: Sha256Schema,
    purpose: z.enum(['quality', 'acceptance-correction', 'correction']),
    command_policy_digest: Sha256Schema,
    cycle: z.number().int().positive().optional(),
    attempt: z.number().int().positive().optional(),
    correction_id: z.string().min(1).optional(),
    outcome: z.enum(['passed', 'failed', 'aborted']),
    exit_code: z.number().int().nullable().optional(),
    signal: z.string().nullable().optional(),
    failure: z.string().nullable().optional(),
    duration_ms: z.number().nonnegative(),
    stdout_bytes: z.number().int().nonnegative(),
    stderr_bytes: z.number().int().nonnegative(),
    stdout_sha256: Sha256Schema,
    stderr_sha256: Sha256Schema,
    output_sha256: Sha256Schema,
    result_anchor_digest: Sha256Schema,
    active_owned_processes: z.literal(0),
    cleanup_verified: z.literal(true),
    timestamp: z.string().datetime({ offset: true }),
}).strict();

const ValidatorRecordSchema = z.discriminatedUnion('type', [
    ValidatorRecordStartedSchema,
    ValidatorRecordSettledSchema,
]);

module.exports = {
    ApprovalPhaseSchema,
    ApprovalGateIdSchema,
    normalizePlanOwner,
    normalizeRouteOwner,
    ownerRole,
    MessageRoleSchema,
    MessageRecipientSchema,
    PlanOwnerSchema,
    RevisionContractSchema, RevisionApprovalSchema, RevisionEvidenceSchema,
    TaskIdSchema,
    GitObjectIdSchema,
    Sha256Schema,
    PhaseSchema,
    StateSchema,
    ValidationCommandSchema,
    ContextSchema,
    SpecSchema,
    RouteSchema,
    EvidenceSchema,
    ReviewSchema,
    EventSchema,
    AttemptMetaSchema,
    BaselineIdentitySchema,
    GateStatusSchema,
    SessionStateSchema,
    TaskAuthorityStateSchema,
    SetupActionSchema,
    DualPlanTaskSchema,
    DualPlanManifestSchema,
    DualPlanManifestV1Schema,
    DualPlanManifestV2Schema,
    DualPlanTaskV2Schema,
    CoverageBindingSchema,
    SpecCoverageGateStateSchema,
    CoverageReceiptSchema,
    SpecCoverageSchema,
    CoverageDimensionSchema,
    DecisionLogSchema,
    DecisionLogEntrySchema,
    AcceptancePolicySchema,
    AcceptanceCorrectionStartedCurrentSchema,
    AcceptanceCorrectionStartedLegacySchema,
    SessionEventSchema,
    TaskHandoffRejectionInputSchema,
    QcEvidenceSchema,
    QualityProvenanceSchema,
    QualityEvidenceSchema,
    QualityExecutionArtifactSchema,
    UiEvidenceSchema,
    UiRequirementSchema,
    UiEvidenceRecordSchema,
    ValidatorRecordStartedSchema,
    ValidatorRecordSettledSchema,
    ValidatorRecordSchema,
    normalizeBaselineCorrelation,
    emitBaselineCorrelation,
    validateEventSequence,
    validatePhaseArtifactHashes,
    DualContractError,
    parseContract,
    toDraft7Schema,
};
