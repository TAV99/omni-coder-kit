'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { canonicalizeEvent } = require('./authority-store');
const { saveOriginalWorkspace, persistCheckpoint, prepareCheckpointResume } = require('./checkpoint');
const { createTurnWatchdog, TURN_POLL_MS } = require('./turn-watchdog');
const { prepareTaskWorkspace, collectTaskResultAsync, readTaskBinding, validateTaskPath } = require('./task-workspace');
const { resolveConfiguredWorkerModel, resolveConfiguredWorkerEffort, resolveConfiguredWorkerRuntime, workerConfigurationError } = require('./agy-model');
const { createDualOrchestrator } = require('./orchestrator');
const { createStateStore } = require('./state-store');
const { createConfiguredSnapshotBaseline } = require('./snapshot-policy');
const { runProcess } = require('./agy-runner');
const { createArtifactStore } = require('./artifacts');
const { preparePrivateDependencies, verifyPrivateDependenciesAsync } = require('./private-dependencies');
const { createWorkerWriteFence } = require('./worker-write-fence');
const { resolveAgyPath } = require('./binary-paths');
const { ContextSchema, SpecSchema, RouteSchema, EventSchema, EvidenceSchema, ReviewSchema, parseContract, normalizeBaselineCorrelation,
    validateEventSequence, validatePhaseArtifactHashes } = require('./contracts');

function fail(code, message) {
    const error = new Error(message);
    error.code = code;
    if (code === 'DUAL_ISOLATED_DISCUSSION_FACTORY_REQUIRED') error.category = 'PRECONDITION';
    if (code === 'DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID') error.category = 'TERMINAL';
    if (error.category) error.kind = error.category;
    throw error;
}

// A correction after a rejected handoff carries that rejection's findings
// verbatim (anti-pattern C); without them the worker is told to "address every
// recorded finding" it cannot see (omni-p8-test c2f42f52, LANDING-2 attempt 2).
function correctionFindings(task) {
    const previous = (task.previousAttempts || []).at(-1)?.handoffRejection;
    if (!previous || previous.attempt !== task.correction.attempt - 1
        || !Array.isArray(previous.findings) || previous.findings.length === 0) return {};
    return { findings: previous.findings };
}

// O6 (Orca: "send fixes to a worker"): a correction after a worker-quality
// failure continues the previous candidate instead of redoing the task from the
// baseline (omni-p8-test: a one-line CSS fix rebuilt three files and broke
// others). Harness and unknown failures still start clean.
function carryForwardPlan(workspaceRoot, task) {
    if (!task.correction) return null;
    const previous = (task.previousAttempts || []).at(-1);
    if (!previous?.workspace?.reference || previous.outcome?.attempt !== task.correction.attempt - 1) return null;
    const { classifyFailure } = require('./correction-policy');
    if (classifyFailure({ ...task, lastOutcome: previous.outcome }).category !== 'worker') return null;
    let verified;
    try { verified = readTaskBinding(workspaceRoot, previous.workspace.reference); } catch { return null; }
    let root;
    try { root = fs.realpathSync.native(verified.workerRoot); } catch { return null; }
    return { fromAttempt: previous.outcome.attempt, workerRoot: root, files: [...verified.binding.allowedFiles].sort() };
}

// Runs after the attempt's baseline is captured, so carried files are ordinary
// candidate changes: reviewed in the diff, fenced, and integrated only via QC.
function applyCarryForward(carry, workerRoot) {
    for (const file of carry.files) {
        const source = path.join(carry.workerRoot, file), target = path.join(workerRoot, file);
        if (!source.startsWith(carry.workerRoot + path.sep) || !target.startsWith(workerRoot + path.sep)) {
            fail('DUAL_TASK_SCOPE_INVALID', 'Carried file escapes its worker root');
        }
        const stat = fs.lstatSync(source, { throwIfNoEntry: false });
        if (stat && !stat.isFile()) fail('DUAL_TASK_SCOPE_INVALID', `Carried file is not a regular file: ${file}`);
        if (stat) {
            fs.mkdirSync(path.dirname(target), { recursive: true });
            fs.writeFileSync(target, fs.readFileSync(source));
            fs.chmodSync(target, stat.mode & 0o777);
        } else if (fs.lstatSync(target, { throwIfNoEntry: false })) fs.unlinkSync(target);
    }
}

function validateRuntime(workerRoot, relativeRunDir) {
    let count = 0;
    function visit(file, depth) {
        if (++count > 2000 || depth > 8) fail('DUAL_ISOLATED_RUNTIME_INVALID', 'Worker runtime exceeds inspection bounds');
        validateTaskPath(workerRoot, file);
        const absolute = path.join(workerRoot, file);
        if (!fs.existsSync(absolute)) return;
        const stat = fs.lstatSync(absolute);
        if (stat.isDirectory()) {
            for (const child of fs.readdirSync(absolute)) visit(`${file}/${child}`, depth + 1);
        } else if (!stat.isFile()) fail('DUAL_ISOLATED_RUNTIME_INVALID', 'Worker runtime requires regular files');
    }
    visit(relativeRunDir, 0);
}

function normalizeCommandString(raw) {
    return String(raw || '')
        .trim()
        .replace(/\s+/g, ' ')
        .replace(/\b(npm|pnpm|yarn|bun|npx|node)\.(cmd|exe|bat)\b/gi, '$1')
        .replace(/\b(npm|pnpm|yarn|bun)\s+run\s+test\b/gi, '$1 test');
}

// POSIX-style words of a reported shell command ('...', "...", backslash), or
// null when the quoting is unbalanced.
function shellWords(raw) {
    const words = [];
    let word = null, quote = null;
    const text = String(raw || '');
    for (let i = 0; i < text.length; i += 1) {
        const ch = text[i];
        if (quote === "'") { if (ch === "'") quote = null; else word += ch; continue; }
        if (quote === '"') {
            if (ch === '"') quote = null;
            else if (ch === '\\' && '"\\$`'.includes(text[i + 1] ?? '')) word += text[++i];
            else word += ch;
            continue;
        }
        if (/\s/.test(ch)) { if (word !== null) { words.push(word); word = null; } continue; }
        word ??= '';
        if (ch === "'" || ch === '"') quote = ch;
        else if (ch === '\\' && i + 1 < text.length) word += text[++i];
        else word += ch;
    }
    if (quote) return null;
    if (word !== null) words.push(word);
    return words;
}

// A worker reports commands as typed in a shell, so an argument with spaces
// arrives quoted (DemoOm: node -e "..."). Match the registered argv against
// the reported words as well as the legacy joined string.
function commandOutputMatches(command, reported) {
    const expectedCmd = normalizeCommandString(`${command.program} ${command.args.join(' ')}`);
    const actualCmd = normalizeCommandString(reported);
    if (actualCmd === expectedCmd || actualCmd.endsWith(expectedCmd)) return true;
    const words = shellWords(reported);
    const expected = [command.program, ...command.args];
    if (!words || words.length < expected.length) return false;
    const tail = words.slice(words.length - expected.length);
    return tail.every((word, i) => (i === 0 ? normalizeCommandString(word) === normalizeCommandString(expected[0]) : word === expected[i]));
}

// The authority adapter owns leases and must supply a guard backed by its live
// ledger. This runner never integrates source or self-certifies Codex QC.
async function runIsolatedTask(options) {
    const { workspaceRoot, sessionId, attempt, planRevision, task, capability, authorize,
        agyCommand = 'agy', agyPrefixArgs = [], processRunner = runProcess } = options;
    const guard = () => {
        if (typeof authorize !== 'function' || authorize({ sessionId, taskId: task?.task_id, planRevision }) !== true) {
            fail('DUAL_ISOLATED_UNAUTHORIZED', 'Current controller task authority is required');
        }
    };
    guard();
    if (!Array.isArray(agyPrefixArgs) || agyPrefixArgs.some((arg) => typeof arg !== 'string' || arg.startsWith('-'))) {
        fail('DUAL_ISOLATED_PROJECT_UNSAFE', 'Isolated workers cannot inherit project, conversation or directory flags');
    }
    if (!capability || typeof capability.version !== 'string' || !capability.version.trim()
        || typeof capability.model !== 'string' || !capability.model.trim()) {
        fail('DUAL_ISOLATED_CAPABILITY_INVALID', 'Verified worker version and model are required');
    }
    const workerModel = resolveConfiguredWorkerModel(workspaceRoot, { model: task.model, worker: task.worker });
    const workerEffort = resolveConfiguredWorkerEffort(workspaceRoot, { effort: task.effort, worker: task.worker });
    const workerRuntime = resolveConfiguredWorkerRuntime(workspaceRoot, { workerRuntime: options.workerRuntime, worker: task.worker });
    const configurationError = workerConfigurationError(workerModel, workerEffort, workerRuntime);
    if (configurationError) fail('DUAL_WORKER_CONFIG_MISSING', configurationError);
    if (capability.model.trim() !== workerModel) {
        fail('DUAL_ISOLATED_CAPABILITY_INVALID', 'Verified capability model differs from configured worker model');
    }
    const carry = carryForwardPlan(workspaceRoot, task);
    const spec = parseContract(SpecSchema, {
        schema_version: 1, task_id: task.task_id, expected_baseline: { kind: 'snapshot', id: '0'.repeat(64) },
        goal: task.goal, allowed_files: task.allowed_files, generated_outputs: task.generated_outputs || [], context_files: task.context_files || [],
        ...(task.dependency_mode ? { dependency_mode: task.dependency_mode } : {}),
        deny_patterns: task.deny_patterns, validation_commands: task.validation_commands,
        ...(task.behavior_commands !== undefined ? { behavior_commands: task.behavior_commands } : {}),
        ...(task.qc_evidence !== undefined ? { qc_evidence: task.qc_evidence } : {}),
        risk_flags: task.risk_flags || [], permission_authority: 'dual-init-dangerous-auto-v1',
        ...(task.correction ? { correction_context: { attempt: task.correction.attempt, reason: task.correction.reason,
            previous_binding_sha256: task.correction.previous_binding_sha256, outcome_code: task.correction.outcome_code,
            ...correctionFindings(task),
            ...(carry ? { carried_from_attempt: carry.fromAttempt, carried_files: carry.files } : {}) } } : {}),
    }, 'isolated registered task');
    const prepareWorkspace = task.revision_id ? require('./task-revision-integration').prepareRevisionWorkspace : prepareTaskWorkspace;
    const prepared = options.reference || prepareWorkspace({ workspaceRoot, sessionId, taskId: task.task_id, attempt, planRevision,
        ...(task.revision_id ? { revisionId: task.revision_id, contractDigest: task.contract_sha256,
            expectedSourceFingerprint: task.source_fingerprint } : {}),
        allowedFiles: spec.allowed_files, generatedOutputs: spec.generated_outputs || [], contextFiles: spec.context_files, denyPatterns: spec.deny_patterns,
        managedRuntime: true, dependencyMode: task.dependency_mode });
    let verifiedBinding;
    try { verifiedBinding = readTaskBinding(workspaceRoot, prepared); }
    catch (error) {
        if (error.code === 'DUAL_TASK_BINDING_INVALID') {
            fail('DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID', 'Task binding differs from the authority reference');
        }
        throw error;
    }
    const { binding, workerRoot: boundRoot } = verifiedBinding;
    const workerRoot = fs.realpathSync.native(boundRoot);
    if (prepared.workerRoot) {
        let referenceRoot;
        try { referenceRoot = fs.realpathSync.native(prepared.workerRoot); }
        catch { fail('DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID', 'Authority worker root cannot be canonicalized'); }
        if (referenceRoot !== workerRoot) {
            fail('DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID', 'Worker root differs from the authority reference');
        }
    }
    if (binding.revisionId !== task.revision_id || binding.contractDigest !== task.contract_sha256
        || binding.sessionId !== sessionId || binding.taskId !== task.task_id || binding.attempt !== attempt
        || binding.planRevision !== planRevision || binding.runtimePath !== `.omni/codex-gemini/runs/${task.task_id}`
        || (binding.dependencyMode || 'none') !== (task.dependency_mode || 'none')
        || JSON.stringify(binding.allowedFiles) !== JSON.stringify(spec.allowed_files)
        || JSON.stringify(binding.generated_outputs || []) !== JSON.stringify(spec.generated_outputs || [])
        || JSON.stringify(binding.contextFiles) !== JSON.stringify(spec.context_files)
        || JSON.stringify(binding.denyPatterns) !== JSON.stringify(spec.deny_patterns)) {
        fail('DUAL_ISOLATED_WORKSPACE_MISMATCH', 'Private workspace binding does not match registered task');
    }
    const reference = { bindingPath: prepared.bindingPath, bindingSha256: prepared.bindingSha256, workerRoot,
        workerBaselineSha256: prepared.workerBaselineSha256, workerContractSha256: prepared.workerContractSha256,
        workerDependencies: prepared.workerDependencies, originalBaseline: prepared.originalBaseline,
        originalWorkspace: prepared.originalWorkspace,
        ...(binding.resumeLineage ? { resumeLineage: binding.resumeLineage } : {}) };
    const attemptDir = path.dirname(path.join(workspaceRoot, reference.bindingPath));
    const attemptArtifacts = createArtifactStore(attemptDir);
    const baselinePath = path.join(attemptDir, 'worker-baseline.json');
    let initialSnapshot;
    if (options.reference) {
        validateTaskPath(workspaceRoot, path.relative(workspaceRoot, baselinePath).replace(/\\/g, '/'));
        const bytes = fs.readFileSync(baselinePath);
        if (crypto.createHash('sha256').update(bytes).digest('hex') !== reference.workerBaselineSha256) {
            fail('DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID', 'Private baseline does not match saved controller reference');
        }
        initialSnapshot = JSON.parse(bytes.toString('utf8'));
    } else {
        initialSnapshot = createConfiguredSnapshotBaseline({ root: workerRoot }).baseline.capture();
        reference.workerBaselineSha256 = attemptArtifacts.writeJsonImmutable('worker-baseline.json', initialSnapshot).sha256;
    }
    if (!reference.originalBaseline) reference.originalBaseline = { path: `${path.dirname(reference.bindingPath)}/worker-baseline.json`, sha256: reference.workerBaselineSha256 };
    if (!options.reference) reference.originalWorkspace = saveOriginalWorkspace(workspaceRoot, reference);
    // Worker phases start from the carried workspace (as a checkpoint resume does);
    // evidence, scope, review and integration still measure from initialSnapshot.
    let carriedSnapshot;
    if (!options.reference && carry) {
        applyCarryForward(carry, workerRoot);
        carriedSnapshot = createConfiguredSnapshotBaseline({ root: workerRoot }).baseline.capture();
        attemptArtifacts.writeJsonImmutable('carry-forward-workspace.json', carriedSnapshot);
    } else if (carry && fs.existsSync(path.join(attemptDir, 'carry-forward-workspace.json'))) {
        carriedSnapshot = JSON.parse(fs.readFileSync(path.join(attemptDir, 'carry-forward-workspace.json'), 'utf8'));
    }
    spec.expected_baseline = initialSnapshot.identity;
    const workerContract = { schema_version: 1, spec,
        capability: { version: capability.version.trim(), model: capability.model.trim(), effort: workerEffort } };
    const contractPath = path.join(attemptDir, 'worker-contract.json');
    if (options.reference) {
        validateTaskPath(workspaceRoot, path.relative(workspaceRoot, contractPath).replace(/\\/g, '/'));
        const bytes = fs.readFileSync(contractPath);
        if (crypto.createHash('sha256').update(bytes).digest('hex') !== reference.workerContractSha256) {
            fail('DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID', 'Worker contract differs from the authority reference');
        }
        if (JSON.stringify(JSON.parse(bytes.toString('utf8'))) !== JSON.stringify(workerContract)) {
            fail('DUAL_SPEC_CORRELATION', 'Prepared task or model changed before resume');
        }
    } else reference.workerContractSha256 = attemptArtifacts.writeJsonImmutable('worker-contract.json', workerContract).sha256;
    let resumeWorkspaceSnapshot;
    if (reference.resumeLineage) {
        const startup = reference.resumeLineage.startupReference;
        validateTaskPath(workspaceRoot, startup.path);
        const bytes = fs.readFileSync(path.join(workspaceRoot, startup.path));
        if (crypto.createHash('sha256').update(bytes).digest('hex') !== startup.sha256) {
            fail('DUAL_CHECKPOINT_TAMPERED', 'Resume startup workspace evidence changed');
        }
        resumeWorkspaceSnapshot = JSON.parse(bytes);
    } else if (carriedSnapshot) resumeWorkspaceSnapshot = carriedSnapshot;
    const env = { ...process.env, GIT_CEILING_DIRECTORIES: path.dirname(workerRoot).replace(/\\/g, '/') };
    for (const name of Object.keys(env)) {
        if (['GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR'].includes(name.toUpperCase())) delete env[name];
    }
    if (options.onPrepared) await options.onPrepared(reference);
    if (task.dependency_mode === 'npm-ci') {
        const deps = await preparePrivateDependencies({ workerRoot, artifactRoot: attemptDir, authorize: () => { guard(); return true; },
            mode: 'npm-ci', reference: reference.workerDependencies, env, spawnImpl: options.spawn, onTick: guard, signal: options.signal });
        reference.workerDependencies = { mode: deps.mode, receiptPath: deps.receiptPath, receiptSha256: deps.receiptSha256 };
        if (options.onDependenciesPrepared) await options.onDependenciesPrepared(reference.workerDependencies);
    }
    const relativeRunDir = `.omni/codex-gemini/runs/${task.task_id}`;
    let expectedReplyBytes = null;
    const validateReplies = () => {
        if (expectedReplyBytes === null && fs.existsSync(path.join(workerRoot, relativeRunDir, 'controller-context.json'))) {
            fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Worker cannot invent controller clarification');
        }
        if (expectedReplyBytes !== null && fs.readFileSync(path.join(workerRoot, relativeRunDir, 'controller-context.json'), 'utf8') !== expectedReplyBytes) {
            fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Worker changed controller clarification data');
        }
    };
    // Restore the exact controller-owned context before a resumed generation seeds.
    const savedReplyPath = path.join(workerRoot, relativeRunDir, 'controller-context.json');
    if (fs.existsSync(savedReplyPath) && options.controllerReplies?.length) {
        expectedReplyBytes = `${JSON.stringify({ task_id: task.task_id, plan_revision: planRevision,
            replies: options.controllerReplies }, null, 2)}\n`;
    }
    let guardFailure;
    // P8 LANDING-4: hashing the private node_modules (313 MB, ~17k files) took ~8 s and
    // ran before and after every relay call and before every spawn (~9 times per
    // review chunk). Only a worker run can change it, so it is verified once after
    // each run (and at the start); other checks keep every cheap guard.
    let dependenciesVerified = false;
    const workerRan = () => { dependenciesVerified = false; };
    const executionController = new AbortController();
    const signal = options.signal ? AbortSignal.any([options.signal, executionController.signal]) : executionController.signal;
    let activeProgress = () => {};
    const spawnWithProgress = (spawn) => spawn && ((...args) => {
        const process = spawn(...args);
        process.stdout?.on('data', () => activeProgress());
        process.stderr?.on('data', () => activeProgress());
        return process;
    });
    const nativeSpawn = options.spawnImpl ?? options.spawn ?? require('node:child_process').spawn;
    // Every AGY seed/turn/nudge/resume/implement uses this spawn boundary.
    // Its descendants inherit the OS fence.
    const writeFence = workerRuntime === 'agy'
        ? createWorkerWriteFence({ sourceRoot: workspaceRoot, workerRoot, spawn: nativeSpawn }) : null;
    const agyCommands = new Set([agyCommand, resolveAgyPath({ env })]);
    const trackedSpawn = spawnWithProgress(writeFence
        ? (command, args, options) => agyCommands.has(command)
            ? writeFence.spawn(command, args, options) : nativeSpawn(command, args, options)
        : nativeSpawn);
    let claudeImplementSpawn;
    // Only isolated authority opts in by default. Direct legacy callers retain their behavior.
    const supervise = async (phase, operation, waitForSettlement = false) => {
        if (!options.turnSafety) return operation();
        const policy = options.turnSafety;
        const watchdog = createTurnWatchdog({ ...policy, phase });
        let failure, timer, lastEvidence;
        const activityPath = path.join(attemptDir, 'last-activity.json');
        const emit = (type, state) => {
            const event = { type, phase, taskId: task.task_id, attempt, ...state };
            fs.appendFileSync(path.join(attemptDir, 'turn-progress.ndjson'), `${JSON.stringify(event)}\n`);
            fs.writeFileSync(activityPath, `${JSON.stringify(event)}\n`);
        };
        // Poll metadata rather than trusting the supervisor's own ticks as worker progress.
        const evidence = () => {
            const entries = [];
            let visited = 0;
            const visit = (relative, depth = 0) => {
                if (depth > 8 || ++visited > 2000) return;
                if (!relative || relative === '.omni' || relative.startsWith('.omni/') || relative.startsWith('.omni\\')) return;
                const absolute = path.join(workerRoot, relative);
                const stat = fs.lstatSync(absolute, { throwIfNoEntry: false });
                if (!stat || stat.isSymbolicLink()) return;
                if (stat.isDirectory()) {
                    for (const name of fs.readdirSync(absolute)) visit(path.join(relative, name), depth + 1);
                } else entries.push([relative, stat.size, stat.mtimeMs, stat.ctimeMs]);
            };
            for (const file of new Set([...spec.allowed_files, ...(spec.generated_outputs || [])])) visit(file);
            return JSON.stringify(entries);
        };
        activeProgress = () => watchdog.activity();
        lastEvidence = evidence();
        emit('turn-start', watchdog.check());
        let rejectStop;
        const stopped = new Promise((resolve, reject) => { rejectStop = reject; });
        stopped.catch(() => {});
        const tick = (completed = false) => {
            if (failure) return;
            try {
                const current = evidence();
                if (current !== lastEvidence) { lastEvidence = current; watchdog.progress(); }
                const state = watchdog.check();
                if (state.soft) emit('soft-budget-warning', state);
                if (state.heartbeat) emit('heartbeat', state);
                if (state.action === 'fail-fast') {
                    failure = Object.assign(new Error(`NO_WRITE_PROGRESS: ${phase} (${state.reason})`),
                        { code: 'DUAL_NO_WRITE_PROGRESS', status: 'NO_WRITE_PROGRESS', turn: state, reference });
                    emit('NO_WRITE_PROGRESS', state);
                    executionController.abort(failure);
                    rejectStop(failure);
                    clearInterval(timer);
                }
                if (state.action === 'nudge' && !completed) {
                    emit('nudge', state);
                    options.onTurnNudge?.({ phase, reference, ...state });
                }
                if (state.action === 'stall') {
                    failure = Object.assign(new Error(`STALLED: ${phase} (${state.reason})`),
                        { code: 'DUAL_TURN_STALLED', status: 'STALLED', turn: state, reference });
                    emit('STALLED', state);
                    executionController.abort(failure);
                    rejectStop(failure);
                    clearInterval(timer);
                }
            } catch (error) { failure = error; executionController.abort(error); rejectStop(error); clearInterval(timer); }
        };
        const pollMs = policy.pollMs ?? Math.min(TURN_POLL_MS, policy.heartbeatMs ?? TURN_POLL_MS);
        if (!Number.isFinite(pollMs) || pollMs <= 0) throw new TypeError('Turn poll interval must be positive');
        timer = setInterval(tick, pollMs);
        try {
            const pending = Promise.resolve().then(operation);
            // CLI cleanup waits for process close, so lease settlement sees exit evidence.
            const result = waitForSettlement ? await pending : await Promise.race([pending, stopped]);
            tick(true);
            if (failure) throw failure;
            emit('turn-complete', watchdog.check());
            return result;
        } catch (error) { throw failure || error; }
        finally { clearInterval(timer); activeProgress = () => {}; stopped.catch(() => {}); }
    };
    const check = async (context = {}) => {
        if (guardFailure) throw guardFailure;
        try {
            guard();
            if (signal.aborted) {
                const error = new Error('Isolated execution aborted', { cause: signal.reason });
                error.code = 'ABORT_ERR';
                throw error;
            }
            if (context.cwd && fs.realpathSync.native(context.cwd) !== workerRoot) {
                fail('DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID', 'Discussion cwd differs from the worker');
            }
            const current = readTaskBinding(workspaceRoot, reference);
            if (fs.realpathSync.native(current.workerRoot) !== workerRoot) {
                fail('DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID', 'Worker root was redirected');
            }
            if (binding.resumeLineage) {
                const lineagePath = `${path.dirname(reference.bindingPath)}/resume-lineage.json`;
                validateTaskPath(workspaceRoot, lineagePath);
                if (canonicalizeEvent(JSON.parse(fs.readFileSync(path.join(workspaceRoot, lineagePath)))) !== canonicalizeEvent(binding.resumeLineage)) {
                    fail('DUAL_CHECKPOINT_TAMPERED', 'Resume lineage differs from its immutable binding');
                }
            }
            for (const [file, hash] of [[baselinePath, reference.workerBaselineSha256],
                [contractPath, reference.workerContractSha256],
                [path.join(workspaceRoot, reference.originalBaseline.path), reference.originalBaseline.sha256],
                ...(reference.resumeLineage ? [[path.join(workspaceRoot, reference.resumeLineage.startupReference.path),
                    reference.resumeLineage.startupReference.sha256]] : [])]) {
                validateTaskPath(workspaceRoot, path.relative(workspaceRoot, file).replace(/\\/g, '/'));
                if (crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex') !== hash) {
                    fail('DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID', 'Execution reference evidence changed');
                }
            }
            validateRuntime(workerRoot, relativeRunDir);
            validateReplies();
            if (reference.workerDependencies && !dependenciesVerified) {
                await verifyPrivateDependenciesAsync({ workerRoot,
                    artifactRoot: attemptDir, reference: reference.workerDependencies, onTick: guard, signal });
                dependenciesVerified = true;
            }
        } catch (error) { guardFailure = error; throw error; }
    };
    // `runsWorker`: the operation may run the worker CLI, so the dependencies are re-verified after it.
    const bracket = (operation, { runsWorker = true } = {}) => async (...args) => {
        await check();
        let originalError;
        try { return await operation(...args); }
        catch (error) { originalError = error; throw error; }
        finally {
            if (runsWorker) workerRan();
            try { await check(); }
            catch (error) {
                if (originalError) originalError.guardDiagnostic = { code: error.code, message: error.message };
                else throw error;
            }
        }
    };
    guard();
    validateRuntime(workerRoot, relativeRunDir);
    let child;
    let executionError;
    try {
    if (options.discussion?.enabled === true) {
        if (typeof options.discussion.createIsolatedDiscussion !== 'function') {
            fail('DUAL_ISOLATED_DISCUSSION_FACTORY_REQUIRED', 'Isolated discussion requires an execution factory');
        }
        await check();
        child = await options.discussion.createIsolatedDiscussion({ workerRoot, reference,
            workerBaselineId: initialSnapshot.identity.id, workerContractSha256: reference.workerContractSha256,
            sessionId, taskId: task.task_id, planRevision, attempt, leaseId: options.leaseId,
            operationId: options.operationId, authorize, capability, workerModel, workerEffort,
            guards: { check, wrapSeed: bracket }, prespawnGuard: check, env,
            spawnImpl: trackedSpawn, signal });
        if (child?.enabled !== true || typeof child.sessionResolver !== 'function' || typeof child.close !== 'function') {
            fail('DUAL_ISOLATED_DISCUSSION_IDENTITY_INVALID', 'Factory did not supply an isolated execution handle');
        }
        await check();
    }
    const discussion = child ? { enabled: true, sessionResolver: bracket(async (context) => {
        const session = await supervise(`${context.phase}-setup`, () => child.sessionResolver(context));
        const relay = { ...session.relay };
        for (const method of ['receive', 'dispatch', 'reconcile', 'inspect']) {
            relay[method] = bracket((...args) => method === 'dispatch'
                ? supervise(context.phase, () => session.relay[method](...args))
                : session.relay[method](...args), { runsWorker: method === 'dispatch' });
        }
        return { ...session, relay };
    }) } : options.discussion;
    // WAITING_RUNTIME (SPEC-SQUAD-P7 §6.1): sleep between probe turns while the
    // lease keeps renewing, bounded by maxWaitMs per execution. Abort ends it.
    let runtimeWaitedMs = 0;
    const runtimeWait = options.runtimeWait ? async (info) => {
        const { probeMs, maxWaitMs, onWait, onResume } = options.runtimeWait;
        if (!(probeMs > 0) || !(maxWaitMs >= probeMs)) fail('DUAL_RUNTIME_WAIT_POLICY_INVALID', 'Runtime wait needs probeMs > 0 and maxWaitMs >= probeMs');
        if (runtimeWaitedMs + probeMs > maxWaitMs) {
            fail('DUAL_RUNTIME_WAIT_EXHAUSTED', `${info.runtime} stayed ${info.kind} beyond the ${Math.round(maxWaitMs / 60000)}-minute wait`);
        }
        await check();
        const waitUntil = new Date(Date.now() + probeMs).toISOString();
        const event = { type: 'runtime-wait', phase: info.phase, taskId: task.task_id, attempt,
            runtime: info.runtime, reason: info.kind, signal: info.signal, waitUntil, waitedMs: runtimeWaitedMs };
        fs.appendFileSync(path.join(attemptDir, 'turn-progress.ndjson'), `${JSON.stringify(event)}\n`);
        if (onWait) await onWait({ ...info, waitUntil });
        await new Promise((resolve, reject) => {
            const done = () => { clearTimeout(timer); signal.removeEventListener('abort', aborted); };
            const aborted = () => { done(); reject(Object.assign(new Error('Runtime wait aborted', { cause: signal.reason }), { code: 'ABORT_ERR' })); };
            const timer = setTimeout(() => { done(); resolve(); }, probeMs);
            if (signal.aborted) aborted(); else signal.addEventListener('abort', aborted, { once: true });
        });
        runtimeWaitedMs += probeMs;
        await check();
        if (onResume) await onResume(info);
    } : undefined;
    const orchestrator = createDualOrchestrator({
        ...(runtimeWait ? { runtimeWait } : {}),
        coverageRoot: workspaceRoot, coverageContext: options.coverageContext || (() => ({ plan: options.plan, session_id: sessionId, baseline: options.coverageBaseline })),
        resumeWorkspaceSnapshot,
        implementHandoff: reference.resumeLineage?.milestone,
        onImplementComplete: async ({ attempt: turnAttempt, evidence }) => {
            await check();
            if (evidence.status !== 'SUCCESS') return;
            const checkpoint = persistCheckpoint({ workspaceRoot, reference, sequence: turnAttempt,
                milestone: options.checkpointMilestone || { summary: `Completed implement: ${task.goal}`, next: 'Continue with remaining work and review' } });
            if (options.onCheckpoint) await options.onCheckpoint(checkpoint);
        },
        cwd: workerRoot, backend: 'snapshot', initialSnapshot, env, agyCommand, agyPrefixArgs, spawn: trackedSpawn,
        ...(options.userNotes ? { userNotes: options.userNotes } : {}),
        ...(options.timeoutMs ? { timeoutMs: options.timeoutMs } : {}),
        workerModel, workerEffort, authoritativeCapabilityEvidence: capability, discussion,
        // The worker root is its own git root (P2b), so codex may run full-auto there.
        workerRuntime,
        workerIsolatedRoot: true, workerCommand: options.workerCommand,
        workerOwnedPaths: binding.workerOwnedPaths || [],
        processRunner: async (invocation, deps) => {
            guard();
            signal.throwIfAborted();
            if (reference.workerDependencies) await verifyPrivateDependenciesAsync({ workerRoot, artifactRoot: attemptDir, reference: reference.workerDependencies,
                onTick: guard, signal: options.signal });
            validateRuntime(workerRoot, relativeRunDir);
            validateReplies();
            if (invocation.cwd !== workerRoot) fail('DUAL_ISOLATED_WORKSPACE_MISMATCH', 'Worker cwd changed');
            // Claude's full-auto implement can edit absolute paths outside cwd.
            // Bind this launch boundary even when a configured launcher is used.
            const implementationSpawn = workerRuntime === 'claude'
                ? (claudeImplementSpawn ??= spawnWithProgress(
                    createWorkerWriteFence({ sourceRoot: workspaceRoot, workerRoot, spawn: nativeSpawn }).spawn))
                : trackedSpawn;
            let result;
            try { result = await supervise('implement', () => processRunner(invocation, { ...deps, spawn: implementationSpawn, signal }), true); }
            finally { workerRan(); }
            validateRuntime(workerRoot, relativeRunDir);
            validateReplies();
            guard();
            return result;
        },
    });
    const runDir = path.join(workerRoot, relativeRunDir);
    if (!fs.existsSync(path.join(runDir, 'events.ndjson'))) {
        orchestrator.newTask(task.task_id);
    } else {
        const resumeStore = createStateStore(runDir, { taskId: task.task_id, expectedBaseline: initialSnapshot.identity });
        for (const phase of resumeStore.activeAttempts().keys()) {
            resumeStore.settleOrphanedAttempt(phase);
        }
    }
    const artifacts = createArtifactStore(runDir);
    if (fs.existsSync(path.join(runDir, 'spec.json'))) {
        const saved = parseContract(SpecSchema, JSON.parse(fs.readFileSync(path.join(runDir, 'spec.json'), 'utf8')), 'saved isolated spec');
        if (JSON.stringify(saved) !== JSON.stringify(spec)) fail('DUAL_SPEC_CORRELATION', 'Isolated spec changed before resume');
    } else artifacts.writeJsonImmutable('spec.json', spec);
    const state = orchestrator.status(task.task_id).state;
    if (state === 'NEW') await orchestrator.runPhase('preflight', task.task_id);
    if (['NEW', 'PREFLIGHT_SAFE'].includes(state)) await orchestrator.runPhase('scout', task.task_id);
    const scoutPath = path.join(runDir, 'context.json');
    const scout = parseContract(ContextSchema, JSON.parse(fs.readFileSync(scoutPath, 'utf8')), 'isolated scout');
    const scoutBaseline = normalizeBaselineCorrelation(scout);
    if (scout.task_id !== task.task_id || scoutBaseline.id !== initialSnapshot.identity.id || scoutBaseline.kind !== 'snapshot') {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Scout does not match private task baseline');
    }
    // Reconnaissance is explicitly read-only and stops before spec routing or implementation.
    if (options.reconnaissanceOnly === true) return { status: 'SCOUT_VALID', reference, scout };
    const questions = scout.open_questions;
    if (options.expectedQuestions && JSON.stringify(options.expectedQuestions) !== JSON.stringify(questions)) {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Scout questions changed after authority recorded them');
    }
    if (questions.length > 20 || questions.some((question) => !question.trim() || question.length > 4096)) {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Scout questions exceed supported bounds');
    }
    const replies = options.controllerReplies || [];
    if (!Array.isArray(replies) || replies.length > 20 || replies.some((reply) => !reply
        || typeof reply.question !== 'string' || typeof reply.answer !== 'string'
        || !reply.answer.trim() || reply.answer.length > 4096 || !questions.includes(reply.question))) {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Controller replies must be bounded answers to scout questions');
    }
    if (questions.some((question) => !replies.some((reply) => reply.question === question))) {
        return { status: 'NEEDS_CONTEXT', reference, questions };
    }
    if (questions.length) {
        const replyPayload = { task_id: task.task_id, plan_revision: planRevision, replies };
        expectedReplyBytes = `${JSON.stringify(replyPayload, null, 2)}\n`;
        const replyPath = path.join(runDir, 'controller-context.json');
        if (fs.existsSync(replyPath)) {
            if (JSON.stringify(JSON.parse(fs.readFileSync(replyPath, 'utf8'))) !== JSON.stringify(replyPayload)) {
                fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Controller context changed after it was consumed');
            }
        } else artifacts.writeJsonImmutable('controller-context.json', replyPayload);
        validateReplies();
    }
    const outcome = await orchestrator.run(task.task_id);
    // The final collection always re-verifies the whole private install.
    workerRan();
    try { await check(); }
    catch (error) { error.finalizationStage = 'post_worker_collection'; throw error; }
    if (outcome.state !== 'CODEX_QC') {
        return { status: 'NEEDS_CONTROLLER', reference, outcome };
    }
    try {
    const artifactHashes = {};
    for (const file of ['events.ndjson', 'context.json', 'spec.json', 'route.json', 'evidence.json', 'review.json',
        ...(questions.length ? ['controller-context.json'] : []),
        ...(['coverage-input.json', 'decision-log.json'].filter((file) => fs.existsSync(path.join(runDir, file))))]) {
        validateTaskPath(workerRoot, `${relativeRunDir}/${file}`);
        artifactHashes[file] = crypto.createHash('sha256').update(fs.readFileSync(path.join(runDir, file))).digest('hex');
    }
    const events = fs.readFileSync(path.join(runDir, 'events.ndjson'), 'utf8').trim().split('\n')
        .map((line) => parseContract(EventSchema, JSON.parse(line), 'isolated phase event'));
    validateEventSequence(events, task.task_id, initialSnapshot.identity);
    validatePhaseArtifactHashes(runDir, events);
    const schemas = { 'context.json': ContextSchema, 'spec.json': SpecSchema, 'route.json': RouteSchema,
        'evidence.json': EvidenceSchema, 'review.json': ReviewSchema };
    const semantic = {};
    for (const [file, schema] of Object.entries(schemas)) {
        const artifact = parseContract(schema, JSON.parse(fs.readFileSync(path.join(runDir, file), 'utf8')), 'isolated artifact');
        const baseline = normalizeBaselineCorrelation(artifact);
        if (artifact.task_id !== task.task_id || baseline.kind !== initialSnapshot.identity.kind || baseline.id !== initialSnapshot.identity.id) {
            fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Worker artifact belongs to another task or baseline');
        }
        semantic[file] = artifact;
    }
    if (JSON.stringify(semantic['spec.json']) !== JSON.stringify(spec)
        || semantic['route.json'].owner !== 'gemini' || semantic['route.json'].model !== workerModel || semantic['route.json'].effort !== workerEffort
        || JSON.stringify(semantic['route.json'].allowed_files) !== JSON.stringify(spec.allowed_files)) {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Worker spec or route does not match registered contract');
    }
    const evidence = semantic['evidence.json'];
    const review = semantic['review.json'];
    if (evidence.status !== 'SUCCESS'
        || !evidence.command_outputs || !evidence.command_outputs.length
        || (Array.isArray(evidence.unverified_items) && evidence.unverified_items.length > 0)
        || spec.validation_commands.some((command) => !evidence.command_outputs
            .some((output) => commandOutputMatches(command, output.command)))) {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Worker evidence is not ready for independent Codex QC');
    }
    let result;
    try { result = await collectTaskResultAsync({ workspaceRoot, reference, onTick: guard, signal: options.signal }); }
    catch (error) { error.finalizationStage = 'post_worker_collection'; throw error; }
    // A carried-forward correction starts from the previous candidate, so its carried
    // files differ from the baseline even when this attempt left them alone: the
    // worker may leave those out of its claim (omni-p8-test LANDING-4 attempt 2).
    const measured = new Set(result.changes.map((change) => change.path));
    const claimed = new Set(evidence.modified_files);
    const carried = new Set(spec.correction_context?.carried_files || []);
    if ([...claimed].some((file) => !measured.has(file)) || [...measured].some((file) => !claimed.has(file) && !carried.has(file))) {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Worker claimed files differ from measured private workspace changes');
    }
    await check();
    if (review.recommendation === 'NEEDS_FIX') {
        fail('DUAL_WORKER_REVIEW_NEEDS_FIX', 'Validated worker review requested corrections; inspect the preserved review findings');
    }
    if (review.recommendation !== 'APPROVE') {
        fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Worker evidence is not ready for independent Codex QC');
    }
    const handoff = { schema_version: 1, status: 'AWAITING_CODEX_QC', reference, result,
        workerBaseline: initialSnapshot.identity, artifactPath: relativeRunDir, artifactHashes };
    const handoffFile = path.join(attemptDir, 'worker-handoff.json');
    let stored;
    if (fs.existsSync(handoffFile)) {
        const bytes = fs.readFileSync(handoffFile);
        if (JSON.stringify(JSON.parse(bytes.toString('utf8'))) !== JSON.stringify(handoff)) {
            fail('DUAL_ISOLATED_EVIDENCE_INVALID', 'Existing isolated handoff changed');
        }
        stored = { path: handoffFile };
    } else stored = attemptArtifacts.writeJsonImmutable('worker-handoff.json', handoff);
    // The artifact store returns canonical paths; relativize against the canonical root too.
    return { ...handoff, handoffPath: path.relative(fs.realpathSync.native(workspaceRoot), fs.realpathSync.native(stored.path)).replace(/\\/g, '/'),
        handoffSha256: crypto.createHash('sha256').update(fs.readFileSync(stored.path)).digest('hex') };
    } catch (error) {
        if (error && typeof error === 'object' && !error.finalizationStage) error.finalizationStage = 'post_worker_collection';
        throw error;
    }
    } catch (error) {
        executionError = ['DUAL_TURN_STALLED', 'DUAL_NO_WRITE_PROGRESS'].includes(signal.reason?.code)
            ? signal.reason : error;
        // Keep why the execution was aborted next to the error it surfaced as (often a killed seed).
        if (signal.aborted && signal.reason && signal.reason !== executionError && executionError && typeof executionError === 'object') {
            executionError.abortReason = { code: signal.reason.code || 'ABORT_ERR', message: String(signal.reason.message || signal.reason).slice(0, 500) };
        }
        throw executionError;
    }
    finally {
        if (typeof child?.close === 'function') {
            try { await child.close(); }
            catch (error) {
                error.discussionQuiescent = false;
                if (executionError) {
                    executionError.discussionQuiescent = false;
                    executionError.discussionCleanupError = error;
                } else throw error;
            }
        }
    }
}

async function resumeIsolatedTask(options) {
    const { workspaceRoot, sessionId, task, planRevision } = options;
    if (typeof options.authorize !== 'function' || options.authorize({ sessionId, taskId: task?.task_id, planRevision }) !== true) {
        fail('DUAL_ISOLATED_UNAUTHORIZED', 'Current controller task authority is required to resume');
    }
    if (options.reference) fail('DUAL_CHECKPOINT_INVALID', 'Resume creates a new authority reference');
    const reference = prepareCheckpointResume(options);
    return runIsolatedTask({ ...options, reference });
}

module.exports = { runIsolatedTask, resumeIsolatedTask, normalizeCommandString, commandOutputMatches, shellWords, carryForwardPlan };
