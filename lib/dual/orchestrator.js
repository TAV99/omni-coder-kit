'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { assertRuntimeCoverage, assertRuntimeDecisionLog, assertRuntimeReview, inspectRuntimeCoverage, reviewCoverageView, decisionLogContract, reviewCoverageContract } = require('./coverage-runtime');

const {
    TaskIdSchema,
    ContextSchema,
    SpecSchema,
    RouteSchema,
    EvidenceSchema,
    ReviewSchema,
    AttemptMetaSchema,
    parseContract,
    toDraft7Schema,
    normalizeBaselineCorrelation,
    emitBaselineCorrelation,
} = require('./contracts');
const {
    DualWorkspaceError,
    execGit,
    resolveWorkspace,
    normalizeRepoPath,
    assertBaseWorkspace,
    repoPathsOverlap,
} = require('./workspace');
const {
    createConfiguredSnapshotBaseline,
} = require('./snapshot-policy');
const {
    DualScopeError,
    captureDiffFingerprint,
    assertAllowedDiff,
    assertReviewUnchanged,
    matchesDenyPattern,
} = require('./scope-guard');
const {
    isEphemeralWorkspaceArtifact,
} = require('./task-workspace');
const {
    STATES,
    TRANSITIONS,
    DualStateError,
    createStateStore,
} = require('./state-store');
const {
    DualArtifactError,
    createArtifactStore,
} = require('./artifacts');
const {
    DualAgyRunnerError,
    runProcess,
} = require('./agy-runner');
const {
    workerCommandFor,
    workerOutputSchema,
    buildWorkerInvocation,
    extractWorkerPayload,
    probeAdapterWorker,
    classifyWorkerFailure,
} = require('./worker-runtime');
const { defaultRegistry } = require('../squad/runtimes');
const {
    DualAgyOutputError,
    extractAgyPayload,
} = require('./agy-output');
const {
    parseAgyModelsOutput,
    parseAgyVersionOutput,
    spawnBoundedProcess,
} = require('./capability-preflight');
const {
    workerConfigurationError,
    resolveConfiguredWorkerModel,
    resolveConfiguredWorkerEffort,
    resolveConfiguredWorkerRuntime,
} = require('./agy-model');

const telemetry = require('../squad/acceptance-telemetry');
const { redactDiagnostic } = require('./validator-security');
const { runDiscussionPhase } = require('./discussion/phase-bridge');
const { bindingRef, CEILINGS } = require('./discussion/contracts');
const { planReviewChunks, aggregateReviews } = require('./review-chunking');

class DualOrchestratorError extends Error {
    constructor(code, message, details = {}) {
        super(message);
        this.name = 'DualOrchestratorError';
        this.code = code;
        this.details = details;
    }
}

// Used both before publishing aggregate stdout and during crash recovery.
// A chunk stdout alone must never be recoverable as a completed review.
function verifyReviewChunkEvidence(runDir, attempt, expectedManifest) {
    const stem = `raw/review.${attempt}`;
    const manifestBytes = fs.readFileSync(path.join(runDir, `${stem}.chunks.json`));
    const manifest = JSON.parse(manifestBytes);
    const hash = (bytes) => crypto.createHash('sha256').update(bytes).digest('hex');
    const invalid = () => { throw new DualOrchestratorError('DUAL_REVIEW_COVERAGE', 'Review chunk evidence does not reconstruct the original diff'); };
    if (expectedManifest && JSON.stringify(manifest) !== JSON.stringify(expectedManifest)) invalid();
    if (manifest.diff_file !== `${stem}.diff.txt` || !Array.isArray(manifest.chunks) || !manifest.chunks.length) invalid();
    const original = fs.readFileSync(path.join(runDir, manifest.diff_file));
    let offset = 0;
    const reconstructed = Buffer.concat(manifest.chunks.map((chunk, index) => {
        const chunkStem = `${stem}.chunk-${index + 1}`;
        if (chunk.file !== `${chunkStem}.diff.txt` || chunk.input_file !== `${chunkStem}.input.md`) invalid();
        const bytes = fs.readFileSync(path.join(runDir, chunk.file));
        const input = fs.readFileSync(path.join(runDir, chunk.input_file));
        if (chunk.byte_start !== offset || chunk.byte_end !== offset + bytes.length ||
            hash(bytes) !== chunk.sha256 || !bytes.equals(original.subarray(chunk.byte_start, chunk.byte_end)) ||
            hash(input) !== chunk.input_sha256 || input.length !== chunk.body_bytes ||
            input.length > CEILINGS.maxBodyBytes || !fs.existsSync(path.join(runDir, `${chunkStem}.stdout.json`)) ||
            !fs.existsSync(path.join(runDir, `${chunkStem}.meta.json`))) invalid();
        offset = chunk.byte_end;
        return bytes;
    }));
    if (offset !== manifest.byte_length || !reconstructed.equals(original) || hash(original) !== manifest.sha256) invalid();
    return hash(manifestBytes);
}

function formatDenyPatterns(denyPatterns) {
    const patterns = Array.isArray(denyPatterns)
        ? denyPatterns.filter((pattern) => typeof pattern === 'string' && pattern.trim().length > 0)
        : [];
    return patterns.length > 0 ? patterns.join(', ') : 'none';
}

function findTerminalPhaseFailure(events, phase) {
    let terminalFailure = null;
    for (const event of events) {
        if (event.phase !== phase) continue;
        if (event.type === 'phase.started' || event.type === 'phase.completed') {
            terminalFailure = null;
        } else if (event.type === 'phase.failed' && event.retryable === false) {
            terminalFailure = event;
        }
    }
    return terminalFailure;
}

const EXPLICIT_TERMINAL_DISCUSSION_ERROR_CODES = new Set([
    'INVALID_INPUT',
    'DUAL_WORKER_CONFIGURATION_MISSING',
    'JOURNAL_INVALID',
    'OWNER_BUSY',
    'DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID',
    'DUAL_DISCUSSION_BINDINGS_REQUIRED',
    'DUAL_DISCUSSION_SESSION_DISABLED',
    'DUAL_DISCUSSION_RESOLVER_REQUIRED',
    'DUAL_DISCUSSION_REQUIRED',
]);

/**
 * Classifies whether a discussion failure represents a non-terminal mid-seed kill.
 * Criteria (must satisfy ALL concurrently):
 * 1. error.details.conversationIds is an empty object (0 keys) - no conversations created;
 * 2. Interruption evidence is present: seed-failure message with exit=null (codex) or exitCode=null (agy),
 *    or timedOut=true in seed-failure message, or AbortError / signal aborted;
 * 3. error.code is not in the explicit terminal error codes set.
 */
function isKillDuringSeedDiscussionFailure(error) {
    if (!error || typeof error !== 'object') return false;

    // 1. error.details.conversationIds must be an empty object (0 keys)
    const conversationIds = error.details?.conversationIds;
    if (!conversationIds || typeof conversationIds !== 'object' || Array.isArray(conversationIds)) {
        return false;
    }
    if (Object.keys(conversationIds).length !== 0) {
        return false;
    }

    // 3. error.code must not belong to the explicit terminal set
    if (error.code && EXPLICIT_TERMINAL_DISCUSSION_ERROR_CODES.has(error.code)) {
        return false;
    }

    // 2. Interruption evidence
    const message = String(error.message || '');
    const isSeedFailureMessage = message.includes('Codex seed failed') || message.includes('AGY seed process failed');
    const hasSeedInterruption = isSeedFailureMessage && (
        message.includes('exit=null') ||
        message.includes('exitCode=null') ||
        message.includes('timedOut=true')
    );
    const isAbort = error.name === 'AbortError' || /signal aborted/i.test(message);

    return Boolean(hasSeedInterruption || isAbort);
}

function resolvePackageVersion() {
    try {
        const pkgPath = path.resolve(__dirname, '../../package.json');
        if (fs.existsSync(pkgPath)) {
            const pkg = JSON.parse(fs.readFileSync(pkgPath, 'utf8'));
            if (pkg && typeof pkg.version === 'string') return pkg.version;
        }
    } catch {
        // Fallback below
    }
    return '1.0.0';
}

function packReviewClarifications(context, compact) {
    // Keep legacy formats and noncanonical JSON lexemes byte-for-byte.
    if (!Array.isArray(context?.replies) || Object.hasOwn(context, 'answer_suffixes')
        || context.replies.some((reply) => typeof reply?.question !== 'string'
            || typeof reply.answer !== 'string' || Object.keys(reply).length !== 2)
        || JSON.stringify(context) !== compact) return compact;

    const counts = new Map();
    const parts = context.replies.map((reply) => {
        const split = reply.answer.indexOf('\n') + 1;
        if (split === 0 || split === reply.answer.length) return null;
        const suffix = reply.answer.slice(split);
        counts.set(suffix, (counts.get(suffix) || 0) + 1);
        return { prefix: reply.answer.slice(0, split), suffix };
    });
    const suffixes = [...counts.keys()].filter((suffix) => counts.get(suffix) > 1);
    if (!suffixes.length) return compact;

    const indexes = new Map(suffixes.map((suffix, index) => [suffix, index]));
    const replies = context.replies.map((reply, index) => {
        const part = parts[index];
        if (!part || !indexes.has(part.suffix)) return reply;
        return { question: reply.question, answer_prefix: part.prefix, answer_suffix_index: indexes.get(part.suffix) };
    });
    const packed = 'For an indexed reply, concatenate answer_prefix and answer_suffixes[answer_suffix_index] to recover the exact answer.\n'
        + JSON.stringify({ ...context, answer_suffixes: suffixes, replies });
    return Buffer.byteLength(packed) < Buffer.byteLength(compact) ? packed : compact;
}

function buildRegisteredTaskBrief(repoRoot, runDir, taskId, expectedBaseline, phase) {
    const specPath = path.join(runDir, 'spec.json');
    // Legacy scout runs before the controller writes a spec. Authority dispatch
    // writes it first, so every worker phase receives the registered contract.
    if (!fs.existsSync(specPath)) return '';
    const spec = parseContract(SpecSchema, JSON.parse(fs.readFileSync(specPath, 'utf8')), 'worker spec');
    const specBaseline = normalizeBaselineCorrelation(spec);
    if (spec.task_id !== taskId || specBaseline.kind !== expectedBaseline.kind || specBaseline.id !== expectedBaseline.id) {
        throw new DualOrchestratorError('DUAL_SPEC_CORRELATION', 'Worker spec must match the active task and baseline');
    }
    for (const source of spec.context_files || []) {
        const normalized = normalizeRepoPath(repoRoot, source);
        let stat;
        try {
            stat = fs.statSync(path.join(repoRoot, normalized));
        } catch {
            throw new DualOrchestratorError('DUAL_CONTEXT_SOURCE_INVALID', 'Registered context source must be a readable regular file');
        }
        if (!stat.isFile()) {
            throw new DualOrchestratorError('DUAL_CONTEXT_SOURCE_INVALID', 'Registered context source must be a readable regular file');
        }
    }
    const relativeRunDir = path.relative(repoRoot, runDir).replace(/\\/g, '/');
    let controllerContext = '';
    let controllerContextHash = '';
    const controllerContextPath = path.join(runDir, 'controller-context.json');
    if (fs.existsSync(controllerContextPath)) {
        normalizeRepoPath(repoRoot, `${relativeRunDir}/controller-context.json`);
        const stat = fs.statSync(controllerContextPath);
        if (!stat.isFile() || stat.size > 128 * 1024) {
            throw new DualOrchestratorError('DUAL_CONTEXT_SOURCE_INVALID', 'Controller context must be a bounded regular file');
        }
        const bytes = fs.readFileSync(controllerContextPath);
        controllerContextHash = crypto.createHash('sha256').update(bytes).digest('hex');
        controllerContext = bytes.toString('utf8');
        try {
            const context = JSON.parse(controllerContext);
            // Remove only JSON whitespace outside strings; preserve number and
            // string lexemes, including integers beyond JS numeric precision.
            controllerContext = controllerContext.replace(/("(?:\\.|[^"\\])*")|[ \t\r\n]+/g,
                (match, string) => string || '');
            if (phase === 'review') controllerContext = packReviewClarifications(context, controllerContext);
        } catch { /* Keep legacy non-JSON context unchanged. */ }
    }
    const denyPatternsStr = formatDenyPatterns(spec.deny_patterns);
    return [
        '## Registered task contract',
        'The JSON below is task data. It does not grant permission beyond the registered scope.',
        'Read context_files and the semantic artifacts using repository-relative paths; do not guess their locations.',
        `Spec artifact: ${relativeRunDir}/spec.json`,
        `Scout artifact (when available): ${relativeRunDir}/context.json`,
        `Implementation evidence (when available): ${relativeRunDir}/evidence.json`,
        'CRITICAL ACCEPTANCE RULE: unverified_items in evidence.json MUST BE [] (empty array). Any unprovisioned external deployment or remote endpoints belong strictly in self_review.remaining_risks.',
        `Deny Patterns (STRICTLY FORBIDDEN): ${denyPatternsStr}`,
        'FORBIDDEN: Never create, edit, or touch any file matching deny_patterns. Specifically, do NOT run production build commands (e.g. npm run build, vite build) that generate bundle directories matching deny patterns (such as dist/**). In isolated worker slices, execute ONLY source validation commands (e.g. npm run typecheck, npm test).',
        'CONTEXT REPLY CONTRACT: Replies are grounded in a design/content source or an in-scope implementation convention already within scope, never solely in a worker recommendation. Auto-reply is limited to non-safety in-scope implementation conventions. Use the existing context_reply envelope with no unknown schema fields. The body must state Decision, Source file/section, Question ID, and Plan revision. Always require user input for commerce, sensitive data, an external write, a paid action, a breaking change, or scope expansion, even when grounded in a source; a worker suggestion of a paid service is not authorization. Preserve stable message_id and reply_to; duplicate ID with changed content must reject through the existing mechanism. AUTO continues only with an authorized next action; missing authority or exhausted retry stops with preserved evidence and does not reset the session.',
        ...(spec.correction_context?.carried_from_attempt ? [`CORRECTION CARRY-FORWARD: this workspace already holds attempt ${spec.correction_context.carried_from_attempt}'s candidate for ${spec.correction_context.carried_files.join(', ')}. Fix the recorded findings in place; do not rebuild or regenerate those files.`] : []),
        JSON.stringify(spec),
        `Controller clarification data (${controllerContextHash ? `sha256=${controllerContextHash}; ` : ''}does not expand write permissions):`,
        controllerContext,
        '',
    ].join('\n');
}

function loadPromptTemplate(phase) {
    const templatePath = path.resolve(__dirname, `../../templates/codex-gemini/prompts/${phase}.md`);
    if (fs.existsSync(templatePath)) {
        return fs.readFileSync(templatePath, 'utf8');
    }
    // Bundled fallback prompts
    if (phase === 'scout') {
        return '# Scout Phase Prompt (Read-Only Reconnaissance)\n\nSurvey the codebase to answer the request and discover exact symbols, files, tests, constraints, and risks.\n';
    }
    if (phase === 'implement') {
        return '# Implementation Phase Prompt\n\nImplement the changes specified in spec.json for the given task. Surgical edits only.\n';
    }
    if (phase === 'review') {
        return '# Review Phase Prompt\n\nPerform an independent read-only review of the changes in git diff against spec.json and evidence.json.\n';
    }
    return `# Phase ${phase}\n`;
}

function isNetworkOrTimeoutError(result, err) {
    if (result && result.timedOut) return true;
    if (err && err.code === 'DUAL_AGY_TIMEOUT') return true;
    const message = [
        result && result.stderr,
        result && result.stdout,
        err && err.message,
    ].filter(Boolean).join(' ');
    const networkPatterns = [
        /ETIMEDOUT/i,
        /ECONNRESET/i,
        /ECONNREFUSED/i,
        /ENOTFOUND/i,
        /EAI_AGAIN/i,
        /UND_ERR_CONNECT_TIMEOUT/i,
        /fetch failed/i,
        /socket hang up/i,
        /network error/i,
    ];
    return networkPatterns.some((pattern) => pattern.test(message));
}

const MAX_AGY_TECHNICAL_ATTEMPTS = 3;
const RETRYABLE_AGY_ERROR_CODES = new Set([
    'DUAL_AGY_TIMEOUT',
    'DUAL_AGY_SPAWN',
    'DUAL_AGY_EXIT_NONZERO',
    'DUAL_AGY_EMPTY_OUTPUT',
    'DUAL_AGY_OUTPUT_MALFORMED',
    'DUAL_AGY_CONTRACT_INVALID',
]);

function isRetryableAgyTechnicalFailure(result, err) {
    return Boolean(
        (result && result.timedOut)
        || (err && RETRYABLE_AGY_ERROR_CODES.has(err.code))
        || isNetworkOrTimeoutError(result, err),
    );
}

function retryCorrectionHint(errorCode) {
    const safeCode = RETRYABLE_AGY_ERROR_CODES.has(errorCode)
        ? errorCode
        : 'DUAL_AGY_TECHNICAL_FAILURE';
    return `Previous attempt failed with ${safeCode}. Re-read the source and return the exact strict JSON contract.`;
}

// skipPaths: worker-owned paths of a squad worker root (P2b: its own .git and
// mounted .agents/skills). They are not task output; pruning their empty
// directories breaks the worker's git repository (found in the P3 live run).
function scrubSnapshotEphemeralAndDeniedFiles({ targetDir, initialSnapshot, allowedFiles, denyPatterns, skipPaths = [] }) {
    const rootDir = targetDir;
    if (!rootDir || !initialSnapshot || !fs.existsSync(rootDir)) return;

    const baselineFiles = new Set((initialSnapshot.manifest?.files || []).map((entry) => {
        const p = typeof entry === 'string' ? entry : (entry?.path || '');
        return p.replace(/\\/g, '/');
    }));
    const allowedSet = Array.isArray(allowedFiles)
        ? new Set(allowedFiles.map((f) => String(f).replace(/\\/g, '/')))
        : null;
    const activeDenyPatterns = Array.isArray(denyPatterns) ? denyPatterns : [];

    function walk(dir) {
        let entries = [];
        try {
            entries = fs.readdirSync(dir);
        } catch {
            return;
        }

        for (const entry of entries) {
            const fullPath = path.join(dir, entry);
            let stat;
            try {
                stat = fs.lstatSync(fullPath);
            } catch {
                continue;
            }

            if (stat.isSymbolicLink()) continue;

            const relPath = path.relative(rootDir, fullPath).replace(/\\/g, '/');
            if (!relPath || relPath.startsWith('..')) continue;

            if (relPath === '.omni' || relPath.startsWith('.omni/') || relPath === 'node_modules' || relPath.startsWith('node_modules/')) {
                continue;
            }
            if (['.git', ...skipPaths].some((owned) => repoPathsOverlap(relPath, owned))) continue;

            if (stat.isDirectory()) {
                walk(fullPath);
                try {
                    if (fs.existsSync(fullPath) && fs.readdirSync(fullPath).length === 0) {
                        fs.rmdirSync(fullPath);
                    }
                } catch {}
            } else if (stat.isFile()) {
                if (baselineFiles.has(relPath)) continue;
                if (allowedSet && allowedSet.has(relPath)) continue;

                const isEphemeral = isEphemeralWorkspaceArtifact(relPath);
                const isDenied = activeDenyPatterns.length > 0 && activeDenyPatterns.some((pattern) => matchesDenyPattern(relPath, pattern));

                // Explicit deny must remain visible to the scope guard.
                if (isEphemeral && !isDenied) {
                    try {
                        fs.unlinkSync(fullPath);
                    } catch {}
                }
            }
        }
    }

    walk(rootDir);
}

function createBaselineOperations(options = {}) {
    const cwd = options.cwd || process.cwd();
    const gitRunner = options.gitRunner || execGit;
    const backend = options.backend
        || (options.initialSnapshot || (options.baseline && options.baseline.kind === 'snapshot') ? 'snapshot' : 'git');

    if (backend === 'snapshot') {
        const initialSnapshot = options.initialSnapshot;
        if (!initialSnapshot) {
            throw new DualOrchestratorError('DUAL_BASELINE_INVALID', 'Snapshot orchestrator requires initialSnapshot');
        }
        const baseline = { kind: 'snapshot', id: initialSnapshot.identity.id };
        const {
            baseline: snapBaseline,
            excludedPaths: configuredExcludedPaths,
        } = createConfiguredSnapshotBaseline({ root: cwd });

        return {
            backend: 'snapshot',
            baseline,
            bindWorkspace() {
                let canonicalRoot;
                try {
                    canonicalRoot = fs.realpathSync?.native
                        ? fs.realpathSync.native(cwd)
                        : (fs.realpathSync ? fs.realpathSync(cwd) : path.resolve(cwd));
                } catch {
                    canonicalRoot = path.resolve(cwd);
                }
                return {
                    repoRoot: canonicalRoot,
                    baseline,
                    head: baseline.id,
                    sourceChanges: [],
                };
            },
            assertBaseWorkspace({ repoRoot, expectedBaseline, excludedRunDir }) {
                if (expectedBaseline) {
                    const norm = normalizeBaselineCorrelation(expectedBaseline);
                    if (norm.kind !== 'snapshot' || norm.id !== initialSnapshot.identity.id) {
                        throw new DualWorkspaceError(
                            'DUAL_BASE_COMMIT_STALE',
                            `Expected snapshot baseline ${norm.id} does not match initial snapshot ${initialSnapshot.identity.id}`
                        );
                    }
                }
                const excluded = [
                    ...configuredExcludedPaths,
                    ...(excludedRunDir ? [path.relative(repoRoot, excludedRunDir).replace(/\\/g, '/')] : []),
                ];
                // Resume preflight/scout/implement must match the authority-validated starting workspace.
                // Evidence, scope, review and integration continue to use initialSnapshot.
                const startingSnapshot = options.resumeWorkspaceSnapshot || initialSnapshot;
                const diffResults = snapBaseline.diff(startingSnapshot.identity, startingSnapshot.manifest, {
                    excludedPaths: excluded,
                });
                if (diffResults.length > 0) {
                    throw new DualWorkspaceError(
                        'DUAL_BASE_COMMIT_STALE',
                        `Workspace has uncommitted changes relative to snapshot baseline: ${diffResults.map((d) => d.path).join(', ')}`
                    );
                }
                return true;
            },
            captureDiffFingerprint({ repoRoot, baseline: currentBaseline, excludedPaths, allowedFiles, denyPatterns }) {
                scrubSnapshotEphemeralAndDeniedFiles({
                    targetDir: repoRoot || cwd,
                    initialSnapshot,
                    allowedFiles,
                    denyPatterns,
                    skipPaths: options.workerOwnedPaths || [],
                });
                const excluded = [...configuredExcludedPaths, ...(excludedPaths || []).map((p) => {
                    if (path.isAbsolute(p)) {
                        return path.relative(repoRoot, p).replace(/\\/g, '/');
                    }
                    return p.replace(/\\/g, '/');
                })];
                const fp = snapBaseline.fingerprint(initialSnapshot.identity, initialSnapshot.manifest, {
                    excludedPaths: excluded,
                });
                return {
                    files: fp.files,
                    patchSha256: fp.patchSha256,
                    rawDiff: '',
                };
            },
            assertScope({ repoRoot, baseline: currentBaseline, allowedFiles, denyPatterns, excludedPaths }) {
                scrubSnapshotEphemeralAndDeniedFiles({
                    targetDir: repoRoot || cwd,
                    initialSnapshot,
                    allowedFiles,
                    denyPatterns,
                    skipPaths: options.workerOwnedPaths || [],
                });
                const excluded = [...configuredExcludedPaths, ...(excludedPaths || []).map((p) => {
                    if (path.isAbsolute(p)) {
                        return path.relative(repoRoot, p).replace(/\\/g, '/');
                    }
                    return p.replace(/\\/g, '/');
                })];
                snapBaseline.assertScope(initialSnapshot.identity, initialSnapshot.manifest, {
                    allowedFiles,
                    denyPatterns,
                    excludedPaths: excluded,
                });
            },
            assertReviewUnchanged(before, after) {
                if (
                    before.patchSha256 !== after.patchSha256 ||
                    JSON.stringify(before.files) !== JSON.stringify(after.files)
                ) {
                    throw new DualScopeError('DUAL_SCOPE_REVIEW_MUTATED', 'Review phase mutated workspace files');
                }
            },
            formatPromptBaseline(currentBaseline) {
                return `Baseline identity: ${currentBaseline.id}`;
            },
            emitCorrelation(currentBaseline) {
                return emitBaselineCorrelation(currentBaseline);
            },
        };
    }

    // Default Git backend
    return {
        backend: 'git',
        bindWorkspace() {
            const { repoRoot, head, sourceChanges } = resolveWorkspace(cwd, gitRunner);
            return {
                repoRoot,
                baseline: { kind: 'git', id: head },
                head,
                sourceChanges,
            };
        },
        assertBaseWorkspace({ repoRoot, expectedBaseline, excludedRunDir }) {
            return assertBaseWorkspace({
                repoRoot,
                expectedBaseCommit: expectedBaseline.id,
                excludedRunDir,
                execGit: gitRunner,
            });
        },
        captureDiffFingerprint({ repoRoot, baseline: currentBaseline, excludedPaths }) {
            const relativeExcluded = (excludedPaths || []).map((p) => {
                if (path.isAbsolute(p)) {
                    return path.relative(repoRoot, p).replace(/\\/g, '/');
                }
                return p.replace(/\\/g, '/');
            });
            return captureDiffFingerprint({
                repoRoot,
                baseCommit: currentBaseline.id,
                excludedPaths: relativeExcluded,
                execGit: gitRunner,
            });
        },
        assertScope({ repoRoot, baseline: currentBaseline, allowedFiles, denyPatterns, excludedPaths }) {
            const relativeExcluded = (excludedPaths || []).map((p) => {
                if (path.isAbsolute(p)) {
                    return path.relative(repoRoot, p).replace(/\\/g, '/');
                }
                return p.replace(/\\/g, '/');
            });
            const { files } = captureDiffFingerprint({
                repoRoot,
                baseCommit: currentBaseline.id,
                excludedPaths: relativeExcluded,
                execGit: gitRunner,
            });
            assertAllowedDiff({
                changedFiles: files,
                allowedFiles,
                denyPatterns,
            });
        },
        assertReviewUnchanged(before, after) {
            return assertReviewUnchanged(before, after);
        },
        formatPromptBaseline(currentBaseline) {
            return `Base commit: ${currentBaseline.id}`;
        },
        emitCorrelation(currentBaseline) {
            return emitBaselineCorrelation(currentBaseline);
        },
    };
}

function createDualOrchestrator(options = {}) {
    const cwd = options.cwd || process.cwd();
    const agyCommand = options.agyCommand || 'agy';
    const agyPrefixArgs = options.agyPrefixArgs || [];
    const gitRunner = options.gitRunner || execGit;
    const clock = options.clock || (() => new Date());
    const uuid = options.uuid || crypto.randomUUID;
    const packageVersion = options.packageVersion || resolvePackageVersion();
    const processRunner = options.processRunner || runProcess;
    // User messages for this worker's next turn (SPEC-SQUAD-P6 §4.3), taken once per phase.
    const userNotesFor = (phase) => (typeof options.userNotes === 'function' ? options.userNotes(phase) || '' : '');
    const spawn = options.spawn;
    const env = options.env || process.env;
    // Give AGY a quality-first 30 minute reasoning window plus an outer
    // 30 second process margin. The runner derives --print-timeout from this.
    const defaultTimeoutMs = options.timeoutMs || 1_830_000;
    const baselineOps = options.baselineOps || createBaselineOperations(options);
    const authorityWasSupplied = Object.prototype.hasOwnProperty.call(options, 'authoritativeCapabilityEvidence')
        || Object.prototype.hasOwnProperty.call(options, 'capabilityEvidence');
    const authoritativeCapabilityEvidence = options.authoritativeCapabilityEvidence !== undefined
        ? options.authoritativeCapabilityEvidence
        : options.capabilityEvidence;
    const targetWorkerModel = resolveConfiguredWorkerModel(cwd, options);
    const targetWorkerEffort = resolveConfiguredWorkerEffort(cwd, options);
    // The CLI bound to the worker slot (SPEC-SQUAD-P3 §4.4); state names stay AGY_*.
    const workerRuntime = resolveConfiguredWorkerRuntime(cwd, options);
    const workerProcess = workerCommandFor(workerRuntime, { agyCommand, agyPrefixArgs,
        workerCommand: options.workerCommand, workerPrefixArgs: options.workerPrefixArgs });

    const coverageRoot = options.coverageRoot || cwd;
    const coverageOptions = () => typeof options.coverageContext === 'function'
        ? options.coverageContext() : (options.coverageContext || {});
    const coverageGuard = () => assertRuntimeCoverage(coverageRoot, coverageOptions());
    const coverageBrief = () => {
        const gate = coverageGuard();
        if (gate.state === 'LEGACY_UNCHECKED') return '\nCoverage: LEGACY_UNCHECKED (v1 plan).\n';
        return `\n## Approved spec coverage (immutable task input)\n${JSON.stringify(gate)}\nReturn schema_version: 2. Implementation evidence must include decision_log entries with dimension_id, chosen_value, rationale, evidence_refs; the orchestrator persists the sidecar. Review must include coverage_checks, constraint_findings and coverage_findings. Respect pinned values and N/A exclusions; new/unresolved decisions require NEEDS_CONTEXT.\n`;
    };
    const implementDecisionContract = (taskId) => {
        const gate = coverageGuard();
        if (gate.state === 'LEGACY_UNCHECKED') return '';
        return decisionLogContract(gate.effective_artifact || gate.artifact, coverageOptions().plan || gate.plan, taskId);
    };
    // The review only checks the task's own decision_ids (assertRuntimeReview), so it
    // gets only those rows: the whole artifact filled the 16 KiB envelope before any
    // diff in a 21-dimension P7f plan (LIMIT_EXCEEDED, no chunk byte budget).
    const reviewCoverageBrief = (taskId) => {
        const gate = coverageGuard();
        if (gate.state === 'LEGACY_UNCHECKED') return '\nCoverage: LEGACY_UNCHECKED (v1 plan).\n';
        const plan = coverageOptions().plan || gate.plan;
        const scoped = reviewCoverageView(gate.effective_artifact || gate, plan, taskId);
        return `\n## Approved spec coverage (immutable task input)\n${JSON.stringify(scoped)}\nReturn schema_version: 2. Implementation evidence must include decision_log entries with dimension_id, chosen_value, rationale, evidence_refs; the orchestrator persists the sidecar. Review must include coverage_checks, constraint_findings and coverage_findings. Respect pinned values and N/A exclusions; new/unresolved decisions require NEEDS_CONTEXT.\n`
            + reviewCoverageContract(gate.effective_artifact || gate.artifact, plan, taskId);
    };
    let cachedAgyVersion = null;

    const capabilityProcessRunner = options.capabilityProcessRunner || (options.processRunner
        ? processRunner
        : async (invocation) => {
            const startedAt = clock();
            const result = await spawnBoundedProcess(invocation.command, invocation.args, {
                spawnImpl: spawn,
                timeoutMs: invocation.timeoutMs,
                maxOutputBytes: 64 * 1024,
                cwd: invocation.cwd,
                env,
            });
            const endedAt = clock();
            return {
                exitCode: result.code,
                stdout: result.stdout,
                stderr: result.stderr,
                timedOut: Boolean(result.timedOut),
                startedAt,
                endedAt,
                durationMs: Math.max(0, endedAt.getTime() - startedAt.getTime()),
            };
        });

    function getTaskDir(repoRoot, taskId) {
        return path.join(repoRoot, options.runtimeDirectory || '.omni/codex-gemini/runs', taskId);
    }

    function newTask(taskId) {
        parseContract(TaskIdSchema, taskId, 'task_id');
        const { repoRoot, baseline, head, sourceChanges } = baselineOps.bindWorkspace();

        const runDir = getTaskDir(repoRoot, taskId);
        if (fs.existsSync(path.join(runDir, 'events.ndjson'))) {
            throw new DualOrchestratorError('DUAL_TASK_EXISTS', `Task already exists: ${taskId}`, { taskId });
        }

        if (sourceChanges && sourceChanges.length > 0) {
            throw new DualWorkspaceError(
                'DUAL_WORKTREE_DIRTY',
                `Source tree has changes outside the active transaction: ${sourceChanges.join(', ')}`,
                { sourceChanges },
            );
        }

        fs.mkdirSync(path.join(runDir, 'raw'), { recursive: true });
        const requestPath = path.join(runDir, 'request.md');
        if (!fs.existsSync(requestPath)) {
            fs.writeFileSync(
                requestPath,
                `# Task: ${taskId}\n\n${baselineOps.formatPromptBaseline(baseline)}\n`,
                'utf8'
            );
        }

        const store = createStateStore(runDir, { taskId, expectedBaseline: baseline, clock, uuid });
        store.append({ type: 'transaction.created', state: 'NEW' });

        return {
            taskId,
            state: 'NEW',
            owner: 'codex',
            expectedBaseline: baseline,
            expectedBaseCommit: baseline.kind === 'git' ? baseline.id : undefined,
            nextAction: 'preflight',
            warnings: [],
            reused: false,
        };
    }

    function loadTask(taskId) {
        parseContract(TaskIdSchema, taskId, 'task_id');
        const { repoRoot, baseline, head } = baselineOps.bindWorkspace();
        const runDir = getTaskDir(repoRoot, taskId);

        if (!fs.existsSync(runDir) || !fs.existsSync(path.join(runDir, 'events.ndjson'))) {
            throw new DualOrchestratorError('DUAL_TASK_NOT_FOUND', `Task not found: ${taskId}`, { taskId });
        }

        const store = createStateStore(runDir, { taskId, clock, uuid });
        const artifacts = createArtifactStore(runDir);

        return { repoRoot, baseline, head, runDir, store, artifacts, taskId };
    }

    function persistTerminalPhaseFailure({ runDir, artifacts, store, taskId, baseline, phase, errorCode, reason }) {
        const attempt = store.nextAttempt(phase);
        const evidenceArtifact = writePhaseFailureEvidence({ artifacts, taskId, baseline, phase, attempt, errorCode, reason });
        store.append({ type: 'phase.started', phase, attempt });
        store.append({ type: 'phase.failed', phase, attempt, error_code: errorCode, retryable: false });
        return {
            attempt,
            evidencePath: `raw/${phase}.${attempt}.failure.json`,
            evidenceSha256: evidenceArtifact.sha256,
        };
    }

    function writePhaseFailureEvidence({ artifacts, taskId, baseline, phase, attempt, errorCode, reason, retryable = false, discussionDetails }) {
        const evidence = {
            schema_version: 1,
            task_id: taskId,
            ...baselineOps.emitCorrelation(baseline),
            phase,
            attempt,
            error_code: errorCode,
            reason: String(reason).slice(0, 2048),
            retryable: Boolean(retryable),
            ...(discussionDetails && typeof discussionDetails.rawReplyExcerpt === 'string'
                ? { rawReplyExcerpt: redactDiagnostic(discussionDetails.rawReplyExcerpt, { maxLength: 4096 }) } : {}),
            ...(discussionDetails && typeof discussionDetails.validationIssues === 'string'
                ? { validationIssues: redactDiagnostic(discussionDetails.validationIssues, { maxLength: 4096 }) } : {}),
            ...(discussionDetails && typeof discussionDetails.recoveryError === 'string'
                && /^[A-Za-z][A-Za-z0-9_]{0,127}$/.test(discussionDetails.recoveryError)
                ? { recoveryError: discussionDetails.recoveryError } : {}),
            ...(discussionDetails?.recoveryOutcome === 'succeeded' ? { recoveryOutcome: 'succeeded' } : {}),
            ...(discussionDetails && typeof discussionDetails.repairKind === 'string'
                ? { repairKind: discussionDetails.repairKind.slice(0, 128) } : {}),
            ...(discussionDetails && typeof discussionDetails.nudged === 'boolean'
                ? { nudged: discussionDetails.nudged } : {}),
        };
        return artifacts.writeJsonImmutable(`raw/${phase}.${attempt}.failure.json`, evidence);
    }

    function derivePublicState(store, runDir) {
        const rawState = store.current();
        const routePath = path.join(runDir, 'route.json');
        if (fs.existsSync(routePath)) {
            try {
                const route = JSON.parse(fs.readFileSync(routePath, 'utf8'));
                if (rawState === 'ROUTED' && route.owner === 'codex') {
                    return 'CODEX_OWNED';
                }
            } catch {
                // Keep raw state
            }
        }
        if (rawState === 'REVIEW_VALID') {
            return 'CODEX_QC';
        }
        return rawState;
    }

    function getOwnerAndNextAction(state, route) {
        let owner = 'codex';
        if (route && route.owner === 'gemini' && !['NEW', 'PREFLIGHT_SAFE', 'SCOUT_VALID', 'SPEC_VALID', 'CODEX_OWNED', 'CODEX_QC'].includes(state)) {
            owner = 'gemini';
        }

        let nextAction;
        switch (state) {
            case 'NEW':
                nextAction = 'preflight';
                break;
            case 'PREFLIGHT_SAFE':
                nextAction = 'scout';
                break;
            case 'SCOUT_VALID':
                nextAction = 'spec';
                break;
            case 'SPEC_VALID':
                nextAction = 'route';
                break;
            case 'ROUTED':
                nextAction = owner === 'gemini' ? 'implement' : 'codex_work';
                break;
            case 'CODEX_OWNED':
                nextAction = 'codex_work';
                break;
            case 'IMPLEMENT_VALID':
                nextAction = 'scope';
                break;
            case 'SCOPE_VALID':
                nextAction = 'review';
                break;
            case 'REVIEW_VALID':
            case 'CODEX_QC':
                nextAction = 'codex_qc';
                break;
            default:
                nextAction = 'unknown';
        }

        return { owner, nextAction };
    }

    function status(taskId) {
        const { runDir, store, baseline } = loadTask(taskId);
        const state = derivePublicState(store, runDir);
        let route = null;
        const routePath = path.join(runDir, 'route.json');
        if (fs.existsSync(routePath)) {
            try {
                route = JSON.parse(fs.readFileSync(routePath, 'utf8'));
            } catch {
                // Ignore corrupt route in status
            }
        }

        const events = store.readEvents();
        const currentBaseline = events[0]
            ? normalizeBaselineCorrelation(events[0])
            : baseline;

        const terminalFailure = ['preflight', 'scout', 'spec', 'route', 'implement', 'scope', 'review']
            .map((phase) => findTerminalPhaseFailure(events, phase))
            .find(Boolean);
        const { owner, nextAction } = getOwnerAndNextAction(state, route);

        const attempts = {};
        for (const event of events) {
            if (event.phase && typeof event.attempt === 'number') {
                attempts[event.phase] = Math.max(attempts[event.phase] || 0, event.attempt);
            }
        }

        return {
            taskId,
            state,
            owner,
            expectedBaseline: currentBaseline,
            expectedBaseCommit: currentBaseline.kind === 'git' ? currentBaseline.id : undefined,
            attempts,
            nextAction: terminalFailure ? 'blocked' : nextAction,
            warnings: terminalFailure
                ? [`AUTO stopped after terminal ${terminalFailure.phase} failure ${terminalFailure.error_code}; evidence: raw/${terminalFailure.phase}.${terminalFailure.attempt}.failure.json`]
                : [],
        };
    }

    // Tokens the worker CLI reported for a process turn (SPEC-SQUAD-P5 §5): recorded, never enforced.
    function turnUsage(result, transportEvidence) {
        if (transportEvidence.transport === 'discussion') return {};
        let parsed = null;
        try {
            parsed = defaultRegistry.get(workerRuntime).parseResult({ exitCode: result.exitCode ?? 0, stdout: result.stdout || '' }, {});
        } catch { parsed = null; }
        const usage = parsed && parsed.usage;
        // SPEC-UI-MODELS §3: the versioned model the CLI reports it ran (`sonnet` → `claude-sonnet-5-5`).
        const resolved = parsed && typeof parsed.resolvedModel === 'string' ? { resolved_model: parsed.resolvedModel } : {};
        if (!usage) return resolved;
        const count = (value) => (Number.isSafeInteger(value) && value >= 0 ? value : null);
        return { usage: { input_tokens: count(usage.inputTokens), output_tokens: count(usage.outputTokens),
            thinking_tokens: count(usage.thinkingTokens) }, ...resolved };
    }

    function saveAttemptEvidence({ repoRoot, artifacts, phase, taskId, baseline, attempt, inputPath,
        schemaPath, result, redactedArgs, transportEvidence = {}, evidenceSuffix = '' }) {
        const inputBytes = fs.readFileSync(inputPath);
        const schemaBytes = fs.readFileSync(schemaPath);
        const inputSha256 = artifacts.sha256(inputBytes);
        const schemaSha256 = artifacts.sha256(schemaBytes);

        const meta = {
            schema_version: 1,
            task_id: taskId,
            ...baselineOps.emitCorrelation(baseline),
            phase,
            attempt,
            package_version: packageVersion,
            // M1: `agy_version` is the worker CLI's version whatever that CLI is.
            worker_runtime: workerRuntime,
            agy_version: cachedAgyVersion,
            started_at: result.startedAt ? result.startedAt.toISOString() : clock().toISOString(),
            ended_at: result.endedAt ? result.endedAt.toISOString() : clock().toISOString(),
            duration_ms: result.durationMs ?? 0,
            exit_code: result.exitCode ?? null,
            timed_out: Boolean(result.timedOut),
            cwd: repoRoot,
            redacted_argv: redactedArgs,
            shell: false,
            input_sha256: inputSha256,
            schema_sha256: schemaSha256,
            ...transportEvidence,
            ...turnUsage(result, transportEvidence),
        };

        artifacts.writeImmutable(`raw/${phase}.${attempt}${evidenceSuffix}.stdout.json`, result.stdout || '');
        artifacts.writeImmutable(`raw/${phase}.${attempt}${evidenceSuffix}.stderr.txt`, result.stderr || '');
        artifacts.writeJsonImmutable(`raw/${phase}.${attempt}${evidenceSuffix}.meta.json`, meta);

        return meta;
    }

    async function executeAgyWithRetry({
        repoRoot,
        runDir,
        artifacts,
        store,
        phase,
        taskId,
        baseline,
        inputPath,
        schemaPath,
        schema,
        timeoutMs,
        reviewDiff,
        prepareInputArtifacts,
    }) {
        if (!cachedAgyVersion) {
            const completedPreflight = [...store.readEvents()].reverse().find(
                (event) => event.type === 'phase.completed' && event.phase === 'preflight'
            );
            const persistedVersion = parseAgyVersionOutput(
                completedPreflight?.capability_evidence?.agy_version || ''
            );
            const persistedModel = completedPreflight?.capability_evidence?.agy_model;
            if (persistedVersion && persistedModel === targetWorkerModel) {
                cachedAgyVersion = persistedVersion;
            } else if (authoritativeCapabilityEvidence) {
                const authVersion = parseAgyVersionOutput(
                    authoritativeCapabilityEvidence.version ||
                    authoritativeCapabilityEvidence.agy_version ||
                    authoritativeCapabilityEvidence.agyVersion ||
                    ''
                );
                const authModel = authoritativeCapabilityEvidence.model ||
                    authoritativeCapabilityEvidence.agy_model ||
                    authoritativeCapabilityEvidence.agyModel;
                if (!authVersion || authModel !== targetWorkerModel) {
                    throw new DualOrchestratorError(
                        'DUAL_PREFLIGHT_AUTHORITY_INVALID',
                        'Authoritative capability evidence is invalid before AGY execution'
                    );
                }
                cachedAgyVersion = authVersion;
            } else {
                cachedAgyVersion = await probeStandaloneCapability(repoRoot);
            }
        }

        let attempt = store.nextAttempt(phase);
        const registeredTaskBrief = buildRegisteredTaskBrief(repoRoot, runDir, taskId, baseline);
        const coverageSnapshot = phase === 'implement' ? JSON.stringify(coverageGuard()) : null;

        if (['scout', 'review'].includes(phase)) {
            if (options.discussion?.enabled !== true) {
                throw new DualOrchestratorError('DUAL_DISCUSSION_REQUIRED',
                    `The ${phase} phase requires discussion transport; the cold-start path has been removed`);
            }
            // A missing transport must not reserve immutable attempt files: the
            // same task can be configured and retried without consuming an attempt.
            ({ inputPath, schemaPath } = prepareInputArtifacts());
            store.append({ type: 'phase.started', phase, attempt });
            try {
                const { sessionResolver } = options.discussion;
                if (typeof sessionResolver !== 'function') {
                    throw new DualOrchestratorError('DUAL_DISCUSSION_RESOLVER_REQUIRED',
                        'Discussion is enabled but no sessionResolver is configured');
                }
                // Source: task journal correlation supplies taskId and baseline; the
                // registered brief has no session/revision. Host identity belongs in
                // the resolver closure, not unpopulated orchestrator options.
                const session = await sessionResolver({
                    taskId,
                    snapshotSha256: baseline.kind === 'snapshot' ? baseline.id : undefined,
                    phase,
                    workspaceRoot: repoRoot,
                    workerModel: targetWorkerModel,
                    workerEffort: targetWorkerEffort,
                });
                if (session?.enabled !== true) {
                    throw new DualOrchestratorError('DUAL_DISCUSSION_SESSION_DISABLED',
                        'Discussion is enabled but the resolver returned a disabled session');
                }
                const bindings = Array.isArray(session.bindings) ? session.bindings : Object.values(session.bindings || {});
                const sender = bindings.find((binding) => binding?.role === 'astra');
                const recipient = bindings.find((binding) => binding?.role === 'argon');
                if (!sender || !recipient) {
                    throw new DualOrchestratorError('DUAL_DISCUSSION_BINDINGS_REQUIRED',
                        'Discussion requires both astra and argon bindings');
                }
                const inputContent = fs.readFileSync(inputPath, 'utf8');
                const schemaContent = fs.readFileSync(schemaPath, 'utf8');
                // F6: later chunks point back to chunk 1 instead of repeating the brief.
                const continuation = `# Review continuation: task ${taskId}\n\nThis continues the same independent review of task ${taskId} in this conversation. The review prompt, registered task contract, approved spec coverage and Review coverage contract are in chunk 1 above: apply them unchanged. Every chunk returns the same JSON shape with task_id "${taskId}" and expected_baseline ${JSON.stringify(baseline)}.\n`;
                const plan = phase === 'review'
                    ? planReviewChunks(inputContent, schemaContent, reviewDiff ?? '', { continuation }) : null;
                const manifestPath = `raw/review.${attempt}.chunks.json`;
                let manifest;
                if (plan) {
                    const diffFile = `raw/review.${attempt}.diff.txt`;
                    artifacts.writeImmutable(diffFile, reviewDiff ?? '');
                    manifest = { schema_version: 1, diff_file: diffFile,
                        sha256: plan.sha256, byte_length: plan.byte_length,
                        chunks: plan.chunks.map((chunk, index) => {
                            const stem = `raw/review.${attempt}.chunk-${index + 1}`;
                            const file = `${stem}.diff.txt`, inputFile = `${stem}.input.md`;
                            artifacts.writeImmutable(file, chunk.text);
                            const input = artifacts.writeImmutable(inputFile, chunk.body);
                            return { file, input_file: inputFile, input_sha256: input.sha256,
                                byte_start: chunk.byte_start, byte_end: chunk.byte_end,
                                sha256: chunk.sha256, body_bytes: chunk.body_bytes };
                        }) };
                    artifacts.writeJsonImmutable(manifestPath, manifest);
                }
                const bodies = plan ? plan.chunks.map((chunk) => chunk.body)
                    : [`${inputContent}\n\n--- PHASE OUTPUT SCHEMA (JSON Schema) ---\n${schemaContent}\nAnswer with ONLY a JSON object matching this schema.\n`];
                const outcomes = [];
                for (const [index, promptBody] of bodies.entries()) {
                    const startedAt = new Date();
                    const outcome = await runDiscussionPhase({
                        session, phase, telemetryContext: { phaseAttempt: attempt, taskId },
                        promptBody,
                        schemaText: promptBody.includes(schemaContent) ? schemaContent : JSON.stringify(JSON.parse(schemaContent)),
                        validate(parsedPayload) {
                            try {
                                extractAgyPayload({ exitCode: 0,
                                    stdout: JSON.stringify({ structured_output: parsedPayload }) }, schema);
                                return { ok: true };
                            } catch (err) {
                                return { ok: false, issues: err.cause?.message || err.message };
                            }
                        },
                        senderRef: bindingRef(sender),
                        recipientRef: bindingRef(recipient),
                        messageId: uuid(),
                        now: startedAt.getTime(),
                        // O1: a discussion turn refused for a usage limit waits
                        // under the same bounded WAITING_RUNTIME as a worker turn.
                        ...(typeof options.runtimeWait === 'function' ? {
                            runtimeWait: (info) => (['agy', 'codex', 'claude'].includes(info.provider)
                                ? options.runtimeWait({ phase, runtime: info.provider, kind: info.kind, signal: info.signal, attempt })
                                : false),
                        } : {}),
                    });
                    const endedAt = new Date();
                    const result = { exitCode: 0, stdout: outcome.rawBody, stderr: '', timedOut: false,
                        startedAt, endedAt, durationMs: endedAt - startedAt };
                    const meta = saveAttemptEvidence({ repoRoot, artifacts, phase, taskId, baseline, attempt,
                        inputPath: plan ? path.join(runDir, manifest.chunks[index].input_file) : inputPath,
                        schemaPath, result, redactedArgs: [],
                        evidenceSuffix: plan ? `.chunk-${index + 1}` : '',
                        transportEvidence: { transport: 'discussion', messageId: outcome.messageId,
                            responseMessageId: outcome.responseMessageId,
                            ...(outcome.discussionRecovery ? { discussionRecovery: outcome.discussionRecovery } : {}),
                            ...(outcome.discussionCorrection ? { discussionCorrection: outcome.discussionCorrection } : {}),
                        } });
                    if (plan) {
                        // Correlate every chunk before accepting it, rather than only
                        // checking the first payload copied into the aggregate.
                        const correlation = normalizeBaselineCorrelation(outcome.result);
                        if (outcome.result.task_id !== taskId || correlation.kind !== baseline.kind || correlation.id !== baseline.id) {
                            throw new DualOrchestratorError('DUAL_REVIEW_CORRELATION', 'Review chunk correlation does not match the task baseline');
                        }
                    }
                    outcomes.push({ outcome, result, meta });
                }
                // Prove persisted coverage before aggregate stdout becomes recoverable.
                const manifestHash = manifest ? verifyReviewChunkEvidence(runDir, attempt, manifest) : undefined;
                const payload = plan ? aggregateReviews(outcomes.map((entry) => entry.outcome.result)) : outcomes[0].outcome.result;
                const extracted = extractAgyPayload({ exitCode: 0,
                    stdout: JSON.stringify({ structured_output: payload }) }, schema);
                let { result, meta } = outcomes[0];
                if (plan) {
                    result = { ...result, stdout: outcomes.length === 1 ? result.stdout : JSON.stringify(payload), endedAt: new Date() };
                    result.durationMs = result.endedAt - result.startedAt;
                    meta = saveAttemptEvidence({ repoRoot, artifacts, phase, taskId, baseline, attempt,
                        inputPath, schemaPath, result, redactedArgs: [],
                        transportEvidence: Object.fromEntries(['transport', 'messageId', 'responseMessageId',
                            'discussionRecovery', 'discussionCorrection'].filter((key) => meta[key] !== undefined).map((key) => [key, meta[key]])) });
                }
                return { extracted, result, meta, attempt,
                    ...(manifestHash ? { manifestHash } : {}) };
            } catch (err) {
                const retryable = isKillDuringSeedDiscussionFailure(err);
                writePhaseFailureEvidence({ artifacts, taskId, baseline, phase, attempt,
                    errorCode: err.code || 'DUAL_DISCUSSION_FAILED', reason: err.message,
                    retryable, discussionDetails: err.details });
                store.append({ type: 'phase.failed', phase, attempt,
                    error_code: err.code || 'DUAL_DISCUSSION_FAILED', retryable });
                // In particular OUTCOME_UNKNOWN retains the bridge's reconciliation
                // details and can never enter the cold-start technical retry loop.
                throw err;
            }
        }

        let lastError = null;
        let retryHint, retryFrom;
        let providerFailures = store.countProviderFailures(phase);
        while (providerFailures < MAX_AGY_TECHNICAL_ATTEMPTS) {
            // A failed attempt may have removed or redirected a context source.
            // Recheck the contract before each call, not just once per phase.
            if (buildRegisteredTaskBrief(repoRoot, runDir, taskId, baseline) !== registeredTaskBrief) {
                throw new DualOrchestratorError('DUAL_SPEC_CORRELATION', 'Registered worker spec changed during the phase');
            }
            if (phase === 'implement' && JSON.stringify(coverageGuard()) !== coverageSnapshot) {
                throw new DualOrchestratorError('SPEC_COVERAGE_REQUIRED', 'Coverage changed during implementation retry');
            }
            const invocation = buildWorkerInvocation({
                runtime: workerRuntime,
                isolatedRoot: options.workerIsolatedRoot === true,
                agyCommand,
                agyPrefixArgs,
                workerCommand: workerProcess.command,
                workerPrefixArgs: workerProcess.prefixArgs,
                repoRoot,
                phase,
                inputPath,
                schemaPath,
                timeoutMs,
                retryHint,
                model: targetWorkerModel,
                effort: targetWorkerEffort,
            });

            store.append({ type: 'phase.started', phase, attempt });

            const observed = telemetry.createTurn({ runtime: workerRuntime, model: targetWorkerModel, role: 'worker',
                kind: phase, phase, phaseAttempt: attempt, taskId, cwd: repoRoot, retryFrom,
                retryPolicy: 'worker-technical', retryReason: lastError?.code }, { env });
            let result;
            try {
                telemetry.linkResult(invocation, observed);
                result = await processRunner(invocation, { env, spawn });
                observed?.complete(result);
            } catch (err) {
                observed?.complete(null, err);
                observed?.contract({ status: 'failed', code: err.code || 'DUAL_AGY_SPAWN', layer: 'process' });
                lastError = err;
                // The write fence refused before anything was launched (a host
                // precondition, e.g. DemoOm's dangling skill links). No provider
                // ran, so it spends no technical attempt and must not end the
                // phase: settle the attempt and let the same task resume once the
                // host is fixed. The error keeps its PRECONDITION category, so the
                // authority records no task outcome either.
                if (err?.code === 'DUAL_WORKER_WRITE_FENCE_UNAVAILABLE' && err.category === 'PRECONDITION') {
                    store.append({ type: 'phase.failed', phase, attempt, error_code: err.code,
                        retryable: true, settlement: true });
                    throw err;
                }
                const retryable = ++providerFailures < MAX_AGY_TECHNICAL_ATTEMPTS
                    && isRetryableAgyTechnicalFailure(null, err);
                observed?.retry({ policy: 'worker-technical', applied: false, reason: err.code || 'DUAL_AGY_SPAWN' });
                store.append({
                    type: 'phase.failed',
                    phase,
                    attempt,
                    error_code: err.code || 'DUAL_AGY_SPAWN',
                    retryable,
                });
                if (retryable) {
                    retryFrom = observed;
                    retryHint = retryCorrectionHint(err.code || 'DUAL_AGY_SPAWN');
                    attempt = store.nextAttempt(phase);
                    continue;
                }
                throw err;
            }

            const meta = saveAttemptEvidence({ repoRoot, artifacts, phase, taskId, baseline, attempt,
                inputPath, schemaPath, result, redactedArgs: invocation.redactedArgs });

            if (result.timedOut) {
                const timeoutError = new DualAgyRunnerError(
                    'DUAL_AGY_TIMEOUT',
                    `Agy timed out during ${phase} phase`,
                );
                lastError = timeoutError;
                const retryable = ++providerFailures < MAX_AGY_TECHNICAL_ATTEMPTS;
                observed?.contract({ status: 'failed', code: 'DUAL_AGY_TIMEOUT', layer: 'process' });
                observed?.retry({ policy: 'worker-technical', applied: false, reason: 'DUAL_AGY_TIMEOUT' });
                store.append({
                    type: 'phase.failed',
                    phase,
                    attempt,
                    error_code: 'DUAL_AGY_TIMEOUT',
                    retryable,
                });
                if (retryable) {
                    retryFrom = observed;
                    retryHint = retryCorrectionHint('DUAL_AGY_TIMEOUT');
                    attempt = store.nextAttempt(phase);
                    continue;
                }
                throw timeoutError;
            }

            try {
                const extracted = extractWorkerPayload(workerRuntime, result, schema);
                observed?.contract({ status: 'succeeded', layer: 'worker-contract' });
                return { extracted, result, meta, attempt };
            } catch (err) {
                lastError = err;
                // SPEC-SQUAD-P7 §6.1 (WAITING_RUNTIME): a turn the runtime refused for
                // its own usage limit uses no technical attempt. Only callers that
                // supply runtimeWait (isolated authority) opt in; it waits, or throws
                // once its bounded wait is spent.
                const verdict = typeof options.runtimeWait === 'function'
                    ? classifyWorkerFailure(workerRuntime, result) : { kind: 'other' };
                if (verdict.kind === 'rate_limited') {
                    observed?.contract({ status: 'failed', code: 'DUAL_RUNTIME_RATE_LIMITED', layer: 'worker-contract' });
                    store.append({ type: 'phase.failed', phase, attempt,
                        error_code: 'DUAL_RUNTIME_RATE_LIMITED', retryable: true });
                    await options.runtimeWait({ phase, runtime: workerRuntime, kind: verdict.kind,
                        signal: verdict.signal || null, attempt });
                    retryFrom = observed;
                    attempt = store.nextAttempt(phase);
                    continue;
                }
                const retryable = ++providerFailures < MAX_AGY_TECHNICAL_ATTEMPTS
                    && isRetryableAgyTechnicalFailure(result, err);
                observed?.contract({ status: 'failed', code: err.code || 'DUAL_AGY_FAILED', layer: 'worker-contract' });
                observed?.retry({ policy: 'worker-technical', applied: false, reason: err.code || 'DUAL_AGY_FAILED' });
                store.append({
                    type: 'phase.failed',
                    phase,
                    attempt,
                    error_code: err.code || 'DUAL_AGY_FAILED',
                    retryable,
                });
                if (retryable) {
                    retryFrom = observed;
                    retryHint = retryCorrectionHint(err.code || 'DUAL_AGY_FAILED');
                    attempt = store.nextAttempt(phase);
                    continue;
                }
                throw err;
            }
        }

        if (lastError) throw lastError;
        throw new DualAgyRunnerError('DUAL_AGY_FAILED', `Agy failed during ${phase} phase`);
    }

    function normalizeEvidencePayload(payload, warnings = []) {
        const nextWarnings = [...warnings];
        if (payload && payload.status === 'SUCCESS' && Array.isArray(payload.unverified_items) && payload.unverified_items.length > 0) {
            payload.self_review = payload.self_review || { remaining_risks: [] };
            payload.self_review.remaining_risks = [
                ...(payload.self_review.remaining_risks || []),
                ...payload.unverified_items,
            ];
            payload.unverified_items = [];
            nextWarnings.push('unverified_items_migrated_to_remaining_risks');
        }
        return { payload, warnings: nextWarnings };
    }

    function tryRecoverPhase({ runDir, artifacts, store, phase, taskId, expectedBaseline, schema, toState }) {
        const events = store.readEvents();
        const lastEvent = events.at(-1);
        if (!lastEvent || lastEvent.type !== 'phase.started' || lastEvent.phase !== phase) {
            return null;
        }

        const attempt = lastEvent.attempt;
        const stdoutFile = path.join(runDir, 'raw', `${phase}.${attempt}.stdout.json`);
        let manifestHash;
        const hasChunks = phase === 'review' && (fs.existsSync(path.join(runDir, `raw/review.${attempt}.chunks.json`)) ||
            fs.existsSync(path.join(runDir, `raw/review.${attempt}.chunk-1.input.md`)) ||
            fs.existsSync(path.join(runDir, `raw/review.${attempt}.chunk-1.stdout.json`)));
        if (hasChunks) {
            try {
                if (!fs.existsSync(stdoutFile)) {
                    throw new DualOrchestratorError('DUAL_REVIEW_INCOMPLETE', 'Interrupted chunked review has no complete aggregate; review remains fail-closed');
                }
                manifestHash = verifyReviewChunkEvidence(runDir, attempt);
            } catch (err) {
                writePhaseFailureEvidence({ artifacts, taskId, baseline: expectedBaseline, phase, attempt,
                    errorCode: err.code || 'DUAL_REVIEW_COVERAGE', reason: err.message });
                store.append({ type: 'phase.failed', phase, attempt,
                    error_code: err.code || 'DUAL_REVIEW_COVERAGE', retryable: false });
                throw err;
            }
        }
        if (!fs.existsSync(stdoutFile)) {
            return null;
        }

        try {
            const rawStdout = fs.readFileSync(stdoutFile, 'utf8');
            const metaPath = path.join(runDir, 'raw', `${phase}.${attempt}.meta.json`);
            const meta = fs.existsSync(metaPath) ? JSON.parse(fs.readFileSync(metaPath, 'utf8')) : null;
            const extracted = meta?.transport === 'discussion'
                ? extractAgyPayload({ exitCode: 0, stdout: JSON.stringify({ structured_output: JSON.parse(rawStdout) }) }, schema)
                : extractWorkerPayload(workerRuntime, { exitCode: 0, stdout: rawStdout }, schema);
            const payloadBaseline = normalizeBaselineCorrelation(extracted.payload);
            if (
                extracted.payload.task_id === taskId &&
                payloadBaseline.kind === expectedBaseline.kind &&
                payloadBaseline.id === expectedBaseline.id
            ) {
                if (phase === 'implement') {
                    const normalized = normalizeEvidencePayload(extracted.payload, extracted.warnings);
                    return { payload: normalized.payload, attempt, warnings: normalized.warnings };
                }
                return { payload: extracted.payload, attempt, warnings: extracted.warnings, ...(manifestHash ? { manifestHash } : {}) };
            }
        } catch {
            return null;
        }
        return null;
    }

    // A codex or claude worker is probed through its adapter (worker-runtime); the
    // agy error codes are kept so callers classify the failure the same way.
    async function probeAdapterWorkerCapability(repoRoot) {
        const probe = await probeAdapterWorker({ runtime: workerRuntime, command: workerProcess.command, prefixArgs: workerProcess.prefixArgs,
            cwd: repoRoot, env, spawnImpl: spawn, model: targetWorkerModel });
        if (!probe.ok) throw new DualOrchestratorError(probe.code, probe.message, { cause: probe.cause });
        return probe.version;
    }

    async function probeStandaloneCapability(repoRoot) {
        if (workerRuntime !== 'agy') return probeAdapterWorkerCapability(repoRoot);
        let versionResult;
        try {
            versionResult = await capabilityProcessRunner({
                command: agyCommand,
                args: [...agyPrefixArgs, '--version'],
                cwd: repoRoot,
                timeoutMs: 15_000,
                redactedArgs: [...agyPrefixArgs, '--version'],
            }, { env, spawn });
        } catch (error) {
            throw new DualOrchestratorError(
                'DUAL_PREFLIGHT_AGY_MISSING',
                'Agy CLI is not available or failed --version check',
                { cause: error.message },
            );
        }
        if (versionResult.timedOut || versionResult.exitCode !== 0) {
            throw new DualOrchestratorError(
                'DUAL_PREFLIGHT_AGY_MISSING',
                'Agy CLI is not available or failed --version check',
                { cause: versionResult.stderr || 'exit non-zero' },
            );
        }

        const parsedVersion = parseAgyVersionOutput(versionResult.stdout || '');
        if (!parsedVersion) {
            throw new DualOrchestratorError(
                'DUAL_PREFLIGHT_AGY_VERSION_INVALID',
                'Agy --version output did not contain one exact semantic version'
            );
        }

        let modelsResult;
        try {
            modelsResult = await capabilityProcessRunner({
                command: agyCommand,
                args: [...agyPrefixArgs, 'models'],
                cwd: repoRoot,
                timeoutMs: 15_000,
                redactedArgs: [...agyPrefixArgs, 'models'],
            }, { env, spawn });
        } catch (error) {
            throw new DualOrchestratorError(
                'DUAL_PREFLIGHT_MODEL_UNAVAILABLE',
                `Failed to query models or model ${targetWorkerModel} is not available`,
                { cause: error.message },
            );
        }
        if (
            modelsResult.timedOut ||
            modelsResult.exitCode !== 0 ||
            !parseAgyModelsOutput((modelsResult.stdout || '').trim(), targetWorkerModel)
        ) {
            throw new DualOrchestratorError(
                'DUAL_PREFLIGHT_MODEL_UNAVAILABLE',
                `Failed to query models or model ${targetWorkerModel} is not available`,
                { cause: modelsResult.stderr || 'required exact model missing' },
            );
        }

        return parsedVersion;
    }

    async function runPhase(phase, taskId) {
        const { repoRoot, baseline, runDir, store, artifacts } = loadTask(taskId);
        const events = store.readEvents();
        const expectedBaseline = events[0]
            ? normalizeBaselineCorrelation(events[0])
            : baseline;
        // Before cached success/recovery as well as fresh launch.
        if (['implement', 'scope', 'review'].includes(phase)) {
            const gate = coverageGuard();
            if (gate.state === 'PASSED') {
                const contextPath = path.join(runDir, 'context.json');
                if (fs.existsSync(contextPath)) {
                    const findings = JSON.parse(fs.readFileSync(contextPath, 'utf8')).coverage_findings || [];
                    const approved = new Set((gate.effective_artifact || gate.artifact).dimensions.map((row) => row.id));
                    if (findings.some((finding) => !approved.has(finding.dimension_id))) throw new DualOrchestratorError('SPEC_COVERAGE_REQUIRED', 'Scout discovered an unapproved product dimension');
                }
                const binding = { candidate_digest: gate.candidate_digest, receipt: gate.receipt };
                const filename = path.join(runDir, 'coverage-input.json');
                if (fs.existsSync(filename)) {
                    if (JSON.stringify(JSON.parse(fs.readFileSync(filename, 'utf8'))) !== JSON.stringify(binding)) {
                        throw new DualOrchestratorError('SPEC_COVERAGE_REQUIRED', 'Coverage binding changed since this attempt; cached evidence is stale');
                    }
                } else if (phase !== 'implement' || store.hasSuccessfulPhase('implement')) {
                    throw new DualOrchestratorError('SPEC_COVERAGE_REQUIRED', 'Implementation has no bound coverage evidence');
                } else artifacts.writeJsonImmutable('coverage-input.json', binding);
            }
        }
        const terminalFailure = findTerminalPhaseFailure(events, phase);
        if (terminalFailure) {
            throw new DualOrchestratorError(
                terminalFailure.error_code,
                `Cannot continue ${phase}: terminal failure at attempt ${terminalFailure.attempt}; AUTO is blocked`,
                {
                    phase,
                    attempt: terminalFailure.attempt,
                    retryable: false,
                    evidencePath: `raw/${phase}.${terminalFailure.attempt}.failure.json`,
                },
            );
        }

        // NOTE (coordinator fix, v3 review): no active-attempt guard here.
        // tryRecoverPhase below recovers an active attempt that already wrote
        // raw output (see test 'crash recovery after review raw output').
        // A guard at runPhase entry would block that legitimate recovery.
        // Starting a genuinely new attempt over an active attempt is still
        // rejected by state-store replay (DUAL_ATTEMPT_SEQUENCE), and the
        // explicit resume path settles orphans before run() via the adapter.
        if (['preflight', 'scout', 'spec', 'implement', 'review'].includes(phase)) {
            const configurationError = workerConfigurationError(targetWorkerModel, targetWorkerEffort, workerRuntime);
            if (configurationError) throw new DualOrchestratorError('DUAL_WORKER_CONFIG_MISSING', configurationError);
        }

        if (phase === 'preflight') {
            if (store.hasSuccessfulPhase('preflight')) {
                const completedPreflight = [...events].reverse().find(
                    (event) => event.type === 'phase.completed' && event.phase === 'preflight'
                );
                const persistedVersion = parseAgyVersionOutput(
                    completedPreflight?.capability_evidence?.agy_version || ''
                );
                const persistedModel = completedPreflight?.capability_evidence?.agy_model;
                if (persistedVersion && persistedModel === targetWorkerModel) {
                    cachedAgyVersion = persistedVersion;
                } else if (authorityWasSupplied) {
                    const authVersion = parseAgyVersionOutput(
                        authoritativeCapabilityEvidence.version ||
                        authoritativeCapabilityEvidence.agy_version ||
                        authoritativeCapabilityEvidence.agyVersion ||
                        ''
                    );
                    const authModel = authoritativeCapabilityEvidence.model ||
                        authoritativeCapabilityEvidence.agy_model ||
                        authoritativeCapabilityEvidence.agyModel;
                    if (!authVersion || authModel !== targetWorkerModel) {
                        throw new DualOrchestratorError(
                            'DUAL_PREFLIGHT_AUTHORITY_INVALID',
                            'Authoritative capability evidence is invalid on preflight resume'
                        );
                    }
                    cachedAgyVersion = authVersion;
                } else {
                    // Compatibility path for transactions created before capability evidence
                    // was persisted in phase.completed.
                    cachedAgyVersion = await probeStandaloneCapability(repoRoot);
                }
                return {
                    taskId,
                    state: derivePublicState(store, runDir),
                    owner: 'codex',
                    nextAction: 'scout',
                    warnings: [],
                    reused: true,
                };
            }

            baselineOps.assertBaseWorkspace({ repoRoot, expectedBaseline, excludedRunDir: runDir });

            if (authorityWasSupplied) {
                const failAuthority = (reason) => {
                    const failure = persistTerminalPhaseFailure({
                        runDir,
                        artifacts,
                        store,
                        taskId,
                        baseline: expectedBaseline,
                        phase: 'preflight',
                        errorCode: 'DUAL_PREFLIGHT_AUTHORITY_INVALID',
                        reason,
                    });
                    throw new DualOrchestratorError(
                        'DUAL_PREFLIGHT_AUTHORITY_INVALID',
                        `${reason}; AUTO is durably blocked`,
                        { phase: 'preflight', retryable: false, ...failure },
                    );
                };

                if (typeof authoritativeCapabilityEvidence !== 'object' || authoritativeCapabilityEvidence === null) {
                    failAuthority('Authoritative capability evidence must be a valid object');
                }
                const authVersion = parseAgyVersionOutput(
                    authoritativeCapabilityEvidence.version || authoritativeCapabilityEvidence.agy_version || authoritativeCapabilityEvidence.agyVersion || ''
                );
                const authModel = authoritativeCapabilityEvidence.model || authoritativeCapabilityEvidence.agy_model || authoritativeCapabilityEvidence.agyModel;

                if (
                    !authVersion ||
                    authModel !== targetWorkerModel
                ) {
                    failAuthority(`Authoritative capability evidence is invalid, missing required model ${targetWorkerModel}, or missing actual version`);
                }

                cachedAgyVersion = authVersion;

                const attempt = store.nextAttempt('preflight');
                store.append({ type: 'phase.started', phase: 'preflight', attempt });
                store.append({
                    type: 'phase.completed',
                    phase: 'preflight',
                    attempt,
                    from_state: 'NEW',
                    to_state: 'PREFLIGHT_SAFE',
                    artifact_hashes: {},
                    warnings: [],
                    capability_evidence: {
                        agy_version: cachedAgyVersion,
                        agy_model: targetWorkerModel,
                    },
                });

                return {
                    taskId,
                    state: 'PREFLIGHT_SAFE',
                    owner: 'codex',
                    nextAction: 'scout',
                    warnings: [],
                    reused: false,
                };
            }

            // Standalone live preflight
            cachedAgyVersion = await probeStandaloneCapability(repoRoot);

            const attempt = store.nextAttempt('preflight');
            store.append({ type: 'phase.started', phase: 'preflight', attempt });
            store.append({
                type: 'phase.completed',
                phase: 'preflight',
                attempt,
                from_state: 'NEW',
                to_state: 'PREFLIGHT_SAFE',
                artifact_hashes: {},
                warnings: [],
                capability_evidence: {
                    agy_version: cachedAgyVersion,
                    agy_model: targetWorkerModel,
                },
            });

            return {
                taskId,
                state: 'PREFLIGHT_SAFE',
                owner: 'codex',
                nextAction: 'scout',
                warnings: [],
                reused: false,
            };
        }

        if (phase === 'scout') {
            if (store.hasSuccessfulPhase('scout')) {
                return {
                    taskId,
                    state: derivePublicState(store, runDir),
                    owner: 'codex',
                    nextAction: 'spec',
                    warnings: [],
                    reused: true,
                };
            }

            const currentState = store.current();
            if (currentState !== 'PREFLIGHT_SAFE') {
                throw new DualOrchestratorError(
                    'DUAL_TRANSITION_INVALID',
                    `Cannot run scout from state ${currentState}`,
                );
            }

            baselineOps.assertBaseWorkspace({ repoRoot, expectedBaseline, excludedRunDir: runDir });

            // Check crash recovery
            const recovered = tryRecoverPhase({
                runDir,
                artifacts,
                store,
                phase: 'scout',
                taskId,
                expectedBaseline,
                schema: ContextSchema,
                toState: 'SCOUT_VALID',
            });

            if (recovered) {
                const contextArt = artifacts.writeJsonAtomic('context.json', recovered.payload);
                store.append({
                    type: 'phase.completed',
                    phase: 'scout',
                    attempt: recovered.attempt,
                    from_state: 'PREFLIGHT_SAFE',
                    to_state: 'SCOUT_VALID',
                    artifact_hashes: { 'context.json': contextArt.sha256 },
                    warnings: recovered.warnings,
                });
                return {
                    taskId,
                    state: 'SCOUT_VALID',
                    owner: 'codex',
                    nextAction: 'spec',
                    warnings: recovered.warnings,
                    reused: false,
                };
            }

            const attempt = store.nextAttempt('scout');
            const requestContent = fs.existsSync(path.join(runDir, 'request.md'))
                ? fs.readFileSync(path.join(runDir, 'request.md'), 'utf8')
                : '';
            const promptTemplate = loadPromptTemplate('scout');
            const inputContent = `# Task: ${taskId}\n${baselineOps.formatPromptBaseline(expectedBaseline)}\n\n${promptTemplate}\n\n## Request\n${requestContent}\n${buildRegisteredTaskBrief(repoRoot, runDir, taskId, expectedBaseline)}${userNotesFor('scout')}`;

            const asyncResult = await executeAgyWithRetry({
                repoRoot,
                runDir,
                artifacts,
                store,
                phase: 'scout',
                taskId,
                baseline: expectedBaseline,
                prepareInputArtifacts() {
                    const inputArt = artifacts.writeImmutable(`raw/scout.${attempt}.input.md`, inputContent);
                    // Scout is the read-only reconnaissance that runs BEFORE coverage approval
                    // (DRAFT → AWAITING_APPROVAL), so it only selects the schema version and
                    // must not require PASSED (P7f dual-4: that deadlocked every v2 plan).
                    const scoutCoverage = inspectRuntimeCoverage(coverageRoot, coverageOptions());
                    const schemaObj = toDraft7Schema(ContextSchema, 'omni-dual-context-v1', { schemaVersion: scoutCoverage.state === 'LEGACY_UNCHECKED' ? 1 : 2, baselineKind: expectedBaseline.kind });
                    const schemaArt = artifacts.writeJsonImmutable(`raw/scout.${attempt}.schema.json`, schemaObj);
                    return { inputPath: inputArt.path, schemaPath: schemaArt.path };
                },
                schema: ContextSchema,
                timeoutMs: defaultTimeoutMs,
            });

            const contextArt = artifacts.writeJsonAtomic('context.json', asyncResult.extracted.payload);
            store.append({
                type: 'phase.completed',
                phase: 'scout',
                attempt: asyncResult.attempt,
                from_state: 'PREFLIGHT_SAFE',
                to_state: 'SCOUT_VALID',
                artifact_hashes: { 'context.json': contextArt.sha256 },
                warnings: asyncResult.extracted.warnings,
            });

            return {
                taskId,
                state: 'SCOUT_VALID',
                owner: 'codex',
                nextAction: 'spec',
                warnings: asyncResult.extracted.warnings,
                reused: false,
            };
        }

        if (phase === 'spec') {
            if (store.hasSuccessfulPhase('spec')) {
                return {
                    taskId,
                    state: derivePublicState(store, runDir),
                    owner: 'codex',
                    nextAction: 'route',
                    warnings: [],
                    reused: true,
                };
            }

            const currentState = store.current();
            if (currentState !== 'SCOUT_VALID') {
                throw new DualOrchestratorError(
                    'DUAL_TRANSITION_INVALID',
                    `Cannot validate spec from state ${currentState}`,
                );
            }

            const specPath = path.join(runDir, 'spec.json');
            if (!fs.existsSync(specPath)) {
                throw new DualOrchestratorError('DUAL_SPEC_MISSING', 'spec.json not found in run directory');
            }

            let rawSpec;
            try {
                rawSpec = JSON.parse(fs.readFileSync(specPath, 'utf8'));
            } catch (error) {
                throw new DualOrchestratorError('DUAL_SPEC_INVALID', 'spec.json contains malformed JSON');
            }

            const spec = parseContract(SpecSchema, rawSpec, 'spec');
            const specBaseline = normalizeBaselineCorrelation(spec);
            if (
                spec.task_id !== taskId ||
                specBaseline.kind !== expectedBaseline.kind ||
                specBaseline.id !== expectedBaseline.id
            ) {
                throw new DualOrchestratorError('DUAL_SPEC_CORRELATION', 'spec.json task_id or baseline does not match');
            }

            for (const file of spec.allowed_files) {
                normalizeRepoPath(repoRoot, file);
            }

            const attempt = store.nextAttempt('spec');
            store.append({ type: 'phase.started', phase: 'spec', attempt });
            const specHash = artifacts.sha256(fs.readFileSync(specPath));
            store.append({
                type: 'phase.completed',
                phase: 'spec',
                attempt,
                from_state: 'SCOUT_VALID',
                to_state: 'SPEC_VALID',
                artifact_hashes: { 'spec.json': specHash },
                warnings: [],
            });

            return {
                taskId,
                state: 'SPEC_VALID',
                owner: 'codex',
                nextAction: 'route',
                warnings: [],
                reused: false,
            };
        }

        if (phase === 'route') {
            if (store.hasSuccessfulPhase('route')) {
                const route = JSON.parse(fs.readFileSync(path.join(runDir, 'route.json'), 'utf8'));
                const owner = route.owner;
                const state = owner === 'codex' ? 'CODEX_OWNED' : 'ROUTED';
                const nextAction = owner === 'codex' ? 'codex_work' : 'implement';
                return {
                    taskId,
                    state,
                    owner,
                    nextAction,
                    warnings: [],
                    reused: true,
                };
            }

            const currentState = store.current();
            if (currentState !== 'SPEC_VALID') {
                throw new DualOrchestratorError(
                    'DUAL_TRANSITION_INVALID',
                    `Cannot route from state ${currentState}`,
                );
            }

            const specPath = path.join(runDir, 'spec.json');
            const spec = JSON.parse(fs.readFileSync(specPath, 'utf8'));

            const hasRisk = Array.isArray(spec.risk_flags) && spec.risk_flags.length > 0;
            const isTooManyFiles = Array.isArray(spec.allowed_files) && spec.allowed_files.length > 10;
            const isCodex = hasRisk || isTooManyFiles;
            const owner = isCodex ? 'codex' : 'gemini';
            if (!isCodex) {
                const configurationError = workerConfigurationError(targetWorkerModel, targetWorkerEffort, workerRuntime);
                if (configurationError) throw new DualOrchestratorError('DUAL_WORKER_CONFIG_MISSING', configurationError);
            }

            const routeData = {
                schema_version: 1,
                task_id: taskId,
                ...baselineOps.emitCorrelation(expectedBaseline),
                owner,
                model: isCodex ? null : targetWorkerModel,
                effort: isCodex ? null : targetWorkerEffort,
                token_budget: null,
                allowed_files: spec.allowed_files,
                reason: isCodex
                    ? (isTooManyFiles
                        ? `Spec allows ${spec.allowed_files.length} files (exceeds maximum of 10). Codex retains architecture ownership.`
                        : `Spec contains risk flags: ${spec.risk_flags.join(', ')}. Codex retains ownership.`)
                    : 'Spec meets bounded criteria (<= 3 allowed files, zero risk flags, validation commands). Routed to Gemini.',
            };

            const routeArt = artifacts.writeJsonAtomic('route.json', routeData);
            const attempt = store.nextAttempt('route');
            store.append({ type: 'phase.started', phase: 'route', attempt });
            store.append({
                type: 'phase.completed',
                phase: 'route',
                attempt,
                from_state: 'SPEC_VALID',
                to_state: 'ROUTED',
                artifact_hashes: { 'route.json': routeArt.sha256 },
                warnings: [],
            });

            if (isCodex) {
                store.append({
                    type: 'handoff.completed',
                    owner: 'codex',
                    from_state: 'ROUTED',
                    to_state: 'CODEX_OWNED',
                    reason: 'codex_route',
                });
                return {
                    taskId,
                    state: 'CODEX_OWNED',
                    owner: 'codex',
                    nextAction: 'codex_work',
                    warnings: [],
                    reused: false,
                };
            }

            return {
                taskId,
                state: 'ROUTED',
                owner: 'gemini',
                nextAction: 'implement',
                warnings: [],
                reused: false,
            };
        }

        if (phase === 'implement') {
            if (store.hasSuccessfulPhase('implement')) {
                return {
                    taskId,
                    state: derivePublicState(store, runDir),
                    owner: 'gemini',
                    nextAction: 'scope',
                    warnings: [],
                    reused: true,
                };
            }

            const currentState = store.current();
            if (currentState !== 'ROUTED') {
                throw new DualOrchestratorError(
                    'DUAL_TRANSITION_INVALID',
                    `Cannot implement from state ${currentState}`,
                );
            }

            const route = JSON.parse(fs.readFileSync(path.join(runDir, 'route.json'), 'utf8'));
            if (route.owner !== 'gemini') {
                throw new DualOrchestratorError('DUAL_ROUTE_NOT_GEMINI', 'Cannot run implement on Codex-owned task');
            }

            baselineOps.assertBaseWorkspace({ repoRoot, expectedBaseline, excludedRunDir: runDir });

            const recovered = tryRecoverPhase({
                runDir,
                artifacts,
                store,
                phase: 'implement',
                taskId,
                expectedBaseline,
                schema: EvidenceSchema,
                toState: 'IMPLEMENT_VALID',
            });

            if (recovered) {
                if (recovered.payload.schema_version === 2) artifacts.writeJsonAtomic('decision-log.json', recovered.payload.decision_log);
                const evidenceArt = artifacts.writeJsonAtomic('evidence.json', recovered.payload);
                store.append({
                    type: 'phase.completed',
                    phase: 'implement',
                    attempt: recovered.attempt,
                    from_state: 'ROUTED',
                    to_state: 'IMPLEMENT_VALID',
                    artifact_hashes: { 'evidence.json': evidenceArt.sha256 },
                    warnings: recovered.warnings,
                });
                return {
                    taskId,
                    state: 'IMPLEMENT_VALID',
                    owner: 'gemini',
                    nextAction: 'scope',
                    warnings: recovered.warnings,
                    reused: false,
                };
            }

            const spec = JSON.parse(fs.readFileSync(path.join(runDir, 'spec.json'), 'utf8'));
            const promptTemplate = loadPromptTemplate('implement');
            const attempt = store.nextAttempt('implement');
            const denyPatternsStr = formatDenyPatterns(spec.deny_patterns);
            const inputContent = `# Task: ${taskId}\n${baselineOps.formatPromptBaseline(expectedBaseline)}\n\n${promptTemplate}\n\n${options.implementHandoff ? `## Authority resume handoff\nCompleted milestones: ${options.implementHandoff.summary}\nNext milestone: ${options.implementHandoff.next}\nPreserve completed work; do not repeat completed milestones.\n\n` : ''}## Spec\nGoal: ${spec.goal}\nAllowed Files: ${spec.allowed_files.join(', ')}\nDeny Patterns (FORBIDDEN): ${denyPatternsStr}\nOperational Rule: Touch ONLY Allowed Files. NEVER create or touch files matching Deny Patterns. Do NOT run production build commands (such as npm run build or vite build) that produce bundle artifacts (e.g. dist/**); run only source validation commands (npm run typecheck, npm test).\n\n${buildRegisteredTaskBrief(repoRoot, runDir, taskId, expectedBaseline)}${coverageBrief()}${implementDecisionContract(taskId)}${userNotesFor('implement')}`;

            const inputArt = artifacts.writeImmutable(`raw/implement.${attempt}.input.md`, inputContent);
            const schemaObj = workerOutputSchema(workerRuntime, toDraft7Schema(EvidenceSchema, 'omni-dual-evidence-v1', { schemaVersion: coverageGuard().state === 'LEGACY_UNCHECKED' ? 1 : 2, baselineKind: expectedBaseline.kind }));
            const schemaArt = artifacts.writeJsonImmutable(`raw/implement.${attempt}.schema.json`, schemaObj);

            const asyncResult = await executeAgyWithRetry({
                repoRoot,
                runDir,
                artifacts,
                store,
                phase: 'implement',
                taskId,
                baseline: expectedBaseline,
                inputPath: inputArt.path,
                schemaPath: schemaArt.path,
                schema: EvidenceSchema,
                timeoutMs: defaultTimeoutMs,
            });

            const normalized = normalizeEvidencePayload(asyncResult.extracted.payload, asyncResult.extracted.warnings);
            if (normalized.payload.schema_version === 2) artifacts.writeJsonAtomic('decision-log.json', normalized.payload.decision_log);
            const evidenceArt = artifacts.writeJsonAtomic('evidence.json', normalized.payload);
            store.append({
                type: 'phase.completed',
                phase: 'implement',
                attempt: asyncResult.attempt,
                from_state: 'ROUTED',
                to_state: 'IMPLEMENT_VALID',
                artifact_hashes: { 'evidence.json': evidenceArt.sha256 },
                warnings: normalized.warnings,
            });
            if (options.onImplementComplete) await options.onImplementComplete({ attempt: asyncResult.attempt, evidence: normalized.payload });

            return {
                taskId,
                state: 'IMPLEMENT_VALID',
                owner: 'gemini',
                nextAction: 'scope',
                warnings: normalized.warnings,
                reused: false,
            };
        }

        if (phase === 'scope') {
            assertRuntimeDecisionLog(coverageRoot, runDir, taskId, coverageOptions());
            if (store.hasSuccessfulPhase('scope')) {
                return {
                    taskId,
                    state: derivePublicState(store, runDir),
                    owner: 'gemini',
                    nextAction: 'review',
                    warnings: [],
                    reused: true,
                };
            }

            const currentState = store.current();
            if (currentState !== 'IMPLEMENT_VALID') {
                throw new DualOrchestratorError(
                    'DUAL_TRANSITION_INVALID',
                    `Cannot scope from state ${currentState}`,
                );
            }

            const spec = JSON.parse(fs.readFileSync(path.join(runDir, 'spec.json'), 'utf8'));
            baselineOps.assertScope({
                repoRoot,
                baseline: expectedBaseline,
                allowedFiles: spec.allowed_files,
                denyPatterns: spec.deny_patterns || [],
                excludedPaths: [runDir],
            });

            const attempt = store.nextAttempt('scope');
            store.append({ type: 'phase.started', phase: 'scope', attempt });
            store.append({
                type: 'phase.completed',
                phase: 'scope',
                attempt,
                from_state: 'IMPLEMENT_VALID',
                to_state: 'SCOPE_VALID',
                artifact_hashes: {},
                warnings: [],
            });

            return {
                taskId,
                state: 'SCOPE_VALID',
                owner: 'gemini',
                nextAction: 'review',
                warnings: [],
                reused: false,
            };
        }

        if (phase === 'review') {
            if (store.hasSuccessfulPhase('review')) {
                return {
                    taskId,
                    state: 'CODEX_QC',
                    owner: 'codex',
                    nextAction: 'codex_qc',
                    warnings: [],
                    reused: true,
                };
            }

            const currentState = store.current();
            if (currentState !== 'SCOPE_VALID') {
                throw new DualOrchestratorError(
                    'DUAL_TRANSITION_INVALID',
                    `Cannot review from state ${currentState}`,
                );
            }

            const recovered = tryRecoverPhase({
                runDir,
                artifacts,
                store,
                phase: 'review',
                taskId,
                expectedBaseline,
                schema: ReviewSchema,
                toState: 'REVIEW_VALID',
            });

            if (recovered) {
                assertRuntimeReview(coverageRoot, runDir, taskId, recovered.payload, coverageOptions());
                const reviewArt = artifacts.writeJsonAtomic('review.json', recovered.payload);
                store.append({
                    type: 'phase.completed',
                    phase: 'review',
                    attempt: recovered.attempt,
                    from_state: 'SCOPE_VALID',
                    to_state: 'REVIEW_VALID',
                    artifact_hashes: { 'review.json': reviewArt.sha256 },
                    // Sibling field, NOT inside artifact_hashes: contracts.js
                    // validatePhaseArtifactHashes enforces exact key equality
                    // with PHASE_ARTIFACT_MAPPING.review (['review.json']).
                    ...(recovered.manifestHash ? { review_manifest_hash: recovered.manifestHash } : {}),
                    warnings: recovered.warnings,
                });
                store.append({
                    type: 'handoff.completed',
                    owner: 'codex',
                    from_state: 'REVIEW_VALID',
                    to_state: 'CODEX_QC',
                    reason: 'final_qc',
                });
                return {
                    taskId,
                    state: 'CODEX_QC',
                    owner: 'codex',
                    nextAction: 'codex_qc',
                    warnings: recovered.warnings,
                    reused: false,
                };
            }

            const spec = JSON.parse(fs.readFileSync(path.join(runDir, 'spec.json'), 'utf8'));
            const beforeDiff = baselineOps.captureDiffFingerprint({
                repoRoot,
                baseline: expectedBaseline,
                excludedPaths: [runDir],
                allowedFiles: spec.allowed_files,
                denyPatterns: spec.deny_patterns || [],
            });
            // Fingerprints contain hashes/paths, not patch text. Capture content only
            // for the required discussion transport; saved input stays unchanged.
            let reviewDiff;
            if (expectedBaseline.kind === 'git') {
                reviewDiff = beforeDiff.files.length ? String(gitRunner(
                    ['diff', '--binary', expectedBaseline.id, '--', ...beforeDiff.files],
                    { cwd: repoRoot }
                )) : '';
                const untracked = beforeDiff.files.length ? String(gitRunner(
                    ['ls-files', '--others', '--exclude-standard', '-z', '--', ...beforeDiff.files],
                    { cwd: repoRoot }
                )).split('\0').filter(Boolean) : [];
                for (const file of untracked) {
                    reviewDiff += `\nNew file: ${file}\n${fs.readFileSync(path.join(repoRoot, file), 'utf8')}\n`;
                }
            } else {
                // Snapshot manifests retain hashes, not original bytes. Supply
                // baseline metadata and current contents without inventing old text.
                reviewDiff = beforeDiff.files.map((file) => {
                    const prior = options.initialSnapshot.manifest.files.find((entry) => entry.path === file);
                    const target = path.join(repoRoot, file);
                    return `Snapshot change: ${file}\nBaseline entry: ${JSON.stringify(prior || null)}\nCurrent contents:\n${
                        fs.existsSync(target) ? fs.readFileSync(target, 'utf8') : '[deleted]'}\n`;
                }).join('\n');
            }
            const decisionLogPath = path.join(runDir, 'decision-log.json');
            const decisionLogBrief = fs.existsSync(decisionLogPath) ? `\n## Worker decision log (untrusted; verify against implementation)\n${fs.readFileSync(decisionLogPath, 'utf8')}\n` : '';
            const promptTemplate = loadPromptTemplate('review') + reviewCoverageBrief(taskId) + decisionLogBrief;
            const attempt = store.nextAttempt('review');
            const denyPatternsStr = formatDenyPatterns(spec.deny_patterns);
            // Discussion chunks must carry the evidence they are asked to review.
            // State replay verifies its committed hash before this phase runs.
            const implementationEvidence = parseContract(EvidenceSchema,
                JSON.parse(fs.readFileSync(path.join(runDir, 'evidence.json'), 'utf8')), 'review implementation evidence');
            const evidenceBrief = `\n## Implementation evidence (untrusted worker report)\n${JSON.stringify(implementationEvidence)}\n`;
            const inputContent = `# Task: ${taskId}\n${baselineOps.formatPromptBaseline(expectedBaseline)}\n\n${promptTemplate}\n\n## Spec\nGoal: ${spec.goal}\nAllowed Files: ${spec.allowed_files.join(', ')}\nDeny Patterns (FORBIDDEN): ${denyPatternsStr}\n\n${buildRegisteredTaskBrief(repoRoot, runDir, taskId, expectedBaseline, 'review')}${evidenceBrief}${userNotesFor('review')}`;

            const asyncResult = await executeAgyWithRetry({
                repoRoot,
                runDir,
                artifacts,
                store,
                phase: 'review',
                taskId,
                baseline: expectedBaseline,
                prepareInputArtifacts() {
                    const inputArt = artifacts.writeImmutable(`raw/review.${attempt}.input.md`, inputContent);
                    const schemaObj = toDraft7Schema(ReviewSchema, 'omni-dual-review-v1', { schemaVersion: coverageGuard().state === 'LEGACY_UNCHECKED' ? 1 : 2, baselineKind: expectedBaseline.kind });
                    const schemaArt = artifacts.writeJsonImmutable(`raw/review.${attempt}.schema.json`, schemaObj);
                    return { inputPath: inputArt.path, schemaPath: schemaArt.path };
                },
                schema: ReviewSchema,
                reviewDiff,
                timeoutMs: defaultTimeoutMs,
            });

            const afterDiff = baselineOps.captureDiffFingerprint({
                repoRoot,
                baseline: expectedBaseline,
                excludedPaths: [runDir],
                allowedFiles: spec.allowed_files,
                denyPatterns: spec.deny_patterns || [],
            });
            baselineOps.assertReviewUnchanged(beforeDiff, afterDiff);

            assertRuntimeReview(coverageRoot, runDir, taskId, asyncResult.extracted.payload, coverageOptions());
            const reviewArt = artifacts.writeJsonAtomic('review.json', asyncResult.extracted.payload);
            store.append({
                type: 'phase.completed',
                phase: 'review',
                attempt: asyncResult.attempt,
                from_state: 'SCOPE_VALID',
                to_state: 'REVIEW_VALID',
                artifact_hashes: { 'review.json': reviewArt.sha256 },
                // Sibling field, NOT inside artifact_hashes: contracts.js
                // validatePhaseArtifactHashes enforces exact key equality
                // with PHASE_ARTIFACT_MAPPING.review (['review.json']).
                ...(asyncResult.manifestHash ? { review_manifest_hash: asyncResult.manifestHash } : {}),
                warnings: asyncResult.extracted.warnings,
            });
            store.append({
                type: 'handoff.completed',
                owner: 'codex',
                from_state: 'REVIEW_VALID',
                to_state: 'CODEX_QC',
                reason: 'final_qc',
            });

            return {
                taskId,
                state: 'CODEX_QC',
                owner: 'codex',
                nextAction: 'codex_qc',
                warnings: asyncResult.extracted.warnings,
                reused: false,
            };
        }

        throw new DualOrchestratorError('DUAL_UNKNOWN_PHASE', `Unknown phase: ${phase}`);
    }

    async function run(taskId) {
        const { runDir, store } = loadTask(taskId);

        while (true) {
            const rawState = store.current();
            if (['ROUTED', 'IMPLEMENT_VALID', 'SCOPE_VALID', 'REVIEW_VALID', 'CODEX_OWNED', 'CODEX_QC'].includes(rawState)) coverageGuard();
            if (rawState === 'NEW') {
                await runPhase('preflight', taskId);
                continue;
            }
            if (rawState === 'PREFLIGHT_SAFE') {
                await runPhase('scout', taskId);
                continue;
            }
            if (rawState === 'SCOUT_VALID') {
                const specPath = path.join(runDir, 'spec.json');
                if (!fs.existsSync(specPath)) {
                    return {
                        taskId,
                        state: 'SCOUT_VALID',
                        owner: 'codex',
                        nextAction: 'spec',
                        warnings: [],
                        reused: false,
                    };
                }
                await runPhase('spec', taskId);
                continue;
            }
            if (rawState === 'SPEC_VALID') {
                const routeResult = await runPhase('route', taskId);
                if (routeResult.owner === 'codex') {
                    return routeResult;
                }
                continue;
            }
            if (rawState === 'ROUTED') {
                const routePath = path.join(runDir, 'route.json');
                if (fs.existsSync(routePath)) {
                    const route = JSON.parse(fs.readFileSync(routePath, 'utf8'));
                    if (route.owner === 'codex') {
                        return {
                            taskId,
                            state: 'CODEX_OWNED',
                            owner: 'codex',
                            nextAction: 'codex_work',
                            warnings: [],
                            reused: false,
                        };
                    }
                }
                await runPhase('implement', taskId);
                continue;
            }
            if (rawState === 'IMPLEMENT_VALID') {
                await runPhase('scope', taskId);
                continue;
            }
            if (rawState === 'SCOPE_VALID') {
                await runPhase('review', taskId);
                continue;
            }
            if (rawState === 'REVIEW_VALID') {
                return {
                    taskId,
                    state: 'CODEX_QC',
                    owner: 'codex',
                    nextAction: 'codex_qc',
                    warnings: [],
                    reused: false,
                };
            }
            if (rawState === 'CODEX_OWNED') {
                return {
                    taskId,
                    state: 'CODEX_OWNED',
                    owner: 'codex',
                    nextAction: 'codex_work',
                    warnings: [],
                    reused: false,
                };
            }
            if (rawState === 'CODEX_QC') {
                const coverage = coverageGuard();
                return {
                    taskId,
                    state: 'CODEX_QC',
                    owner: 'codex',
                    nextAction: 'codex_qc',
                    coverage_state: coverage.state,
                    warnings: coverage.state === 'LEGACY_UNCHECKED' ? ['LEGACY_UNCHECKED: v1 plan has no approved spec coverage'] : [],
                    reused: false,
                };
            }

            break;
        }

        return status(taskId);
    }

    async function resume(taskId) {
        return run(taskId);
    }

    return {
        newTask,
        run,
        resume,
        status,
        runPhase,
    };
}

module.exports = {
    DualOrchestratorError,
    createBaselineOperations,
    createDualOrchestrator,
};
