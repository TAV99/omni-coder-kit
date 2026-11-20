#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const { startDaemonServer, createDaemonDiscussionHost, discussionEnabledFromEnv, daemonDiscussionOptions } = require('../lib/dual/daemon-server');
const { createAuthorityStore } = require('../lib/dual/authority-store');
const { createOrchestratorAdapter } = require('../lib/dual/orchestrator-adapter');
const { resolveRegisteredAgyProjectId } = require('../lib/dual/agy-project');
const { createTrustedQualityRunner } = require('../lib/dual/quality-runner');
const { createTrustedUiAdapter } = require('../lib/dual/visual-qa');
const { createPlaywrightUiRunner } = require('../lib/dual/ui-runner');
const { NESTED_ENV } = require('../lib/dual/hook-nesting');

function parseArguments(argv) {
    if (argv.length === 2 && argv[0] === '--workspace' && argv[1] && !argv[1].startsWith('--')) {
        return argv[1];
    }
    if (argv.length === 1 && argv[0].startsWith('--workspace=')) {
        const val = argv[0].slice('--workspace='.length);
        if (val.length > 0) {
            return val;
        }
    }
    return null;
}

function createDaemonServerOptions({ workspaceRoot, authorityStore, orchestrator, env = process.env }) {
    // How often the daemon checks it still holds its lock (default 5 s); tests shorten it.
    const lockCheckMs = Number(env.OMNI_DUAL_LOCK_CHECK_MS);
    return {
        ...(Number.isInteger(lockCheckMs) && lockCheckMs > 0 ? { lockCheckMs } : {}),
        workspaceRoot,
        authorityStore,
        orchestrator,
        trustedQualityRunner: createTrustedQualityRunner(),
        // F17: the daemon owns the browser runner, so a required UI gate can pass.
        trustedUiAdapter: createTrustedUiAdapter({ headlessRunner: createPlaywrightUiRunner() }),
    };
}

function createExecutableOrchestrator({ workspaceRoot, authorityStore, agyProjectId, env = process.env }) {
    const discussionHost = discussionEnabledFromEnv(env)
        ? createDaemonDiscussionHost({ authorityStore, workspaceRoot }) : null;
    const orchestrator = createOrchestratorAdapter({
        workspaceRoot,
        authorityStore,
        ...(agyProjectId ? { agyProjectId } : {}),
        ...(discussionHost ? { discussion: daemonDiscussionOptions(discussionHost) } : {}),
    });
    return { orchestrator, discussionHost };
}

// P8 orphaned daemon: a stopped daemon must not live on. Node keeps a process
// alive while any handle remains (a timer, a child, a socket), so the process
// exits once the daemon has stopped. A shutdown that hangs exits after a deadline
// (as Orca's orcad does).
const SHUTDOWN_DEADLINE_MS = 60_000;

// At the deadline the graceful path has already failed. P8 LANDING-4: with the libuv
// threadpool wedged, process.exit itself hung (Node joins the threadpool on exit), so
// the deadline kills the process outright.
const hardExit = () => process.kill(process.pid, 'SIGKILL');

async function runDaemon(argv = process.argv.slice(2), { exit = hardExit, shutdownDeadlineMs = SHUTDOWN_DEADLINE_MS,
    serverOptions = {} } = {}) {
    const rawWorkspace = parseArguments(argv);
    if (!rawWorkspace) {
        process.stderr.write('omni-daemon: invalid or missing arguments\nUsage: omni-daemon --workspace <path>\n');
        process.exitCode = 1;
        return;
    }
    // Everything this daemon spawns (discussion seeds/turns, reviewer QC,
    // workers, quality checks) inherits this, so the project's omni hooks step
    // aside for omni's own nested turns (lib/dual/hook-nesting.js). The
    // orchestrator is never started by the daemon.
    process.env[NESTED_ENV] = '1';

    if (!fs.existsSync(rawWorkspace)) {
        process.stderr.write(`omni-daemon error: workspace directory does not exist: ${rawWorkspace}\n`);
        process.exitCode = 1;
        return;
    }

    let canonicalWorkspace;
    try {
        canonicalWorkspace = fs.realpathSync?.native
            ? fs.realpathSync.native(rawWorkspace)
            : fs.realpathSync(rawWorkspace);
    } catch (err) {
        process.stderr.write(`omni-daemon error: failed to resolve canonical workspace: ${err.message}\n`);
        process.exitCode = 1;
        return;
    }

    const authorityDir = path.join(canonicalWorkspace, '.omni', 'runs', 'dual-authority');
    const authorityStore = createAuthorityStore(authorityDir);
    const agyProjectId = resolveRegisteredAgyProjectId(canonicalWorkspace);
    const { orchestrator, discussionHost } = createExecutableOrchestrator({
        workspaceRoot: canonicalWorkspace,
        authorityStore,
        ...(agyProjectId ? { agyProjectId } : {}),
    });

    let daemon;
    try {
        daemon = await startDaemonServer({ ...createDaemonServerOptions({
            workspaceRoot: canonicalWorkspace,
            authorityStore,
            orchestrator,
        }), ...serverOptions });
    } catch (err) {
        if (discussionHost) await discussionHost.closeAll();
        process.stderr.write(`omni-daemon fatal error [${err.code || 'ERR'}]: ${err.message}\n`);
        process.exitCode = 1;
        return;
    }

    let shutdownInProgress = null;
    let deadline = null;
    function armDeadline() {
        if (deadline) return;
        deadline = setTimeout(() => {
            process.stderr.write(`omni-daemon: shutdown exceeded ${shutdownDeadlineMs}ms — killing this process\n`);
            exit(1);
        }, shutdownDeadlineMs);
        deadline.unref?.();
    }
    function handleShutdown() {
        if (!shutdownInProgress) {
            armDeadline();
            shutdownInProgress = daemon.close().catch((err) => {
                process.stderr.write(`omni-daemon shutdown error: ${err.message}\n`);
            });
        }
        return shutdownInProgress;
    }

    process.on('SIGINT', handleShutdown);
    process.on('SIGTERM', handleShutdown);

    // A stop that does not come from a signal (daemon.stop over HTTP, idle timeout,
    // lost lock) gets the same deadline once it starts.
    daemon.stopping?.then?.(armDeadline);
    try {
        await daemon.stopped;
    } finally {
        process.removeListener('SIGINT', handleShutdown);
        process.removeListener('SIGTERM', handleShutdown);
        if (discussionHost) {
            try { await discussionHost.closeAll(); } catch { /* exiting anyway */ }
        }
        if (deadline) clearTimeout(deadline);
    }
    return true;
}

// The entrypoint exits once the daemon stops, so no lingering handle keeps a
// lockless daemon alive. Embedders of runDaemon keep their own process.
function main() {
    // Only a daemon that ran can linger; argument and startup errors end as before.
    return runDaemon().then((ran) => { if (ran) process.exit(process.exitCode ?? 0); }, (err) => {
        process.stderr.write(`omni-daemon fatal error: ${err.message}\n`);
        process.exit(1);
    });
}

if (require.main === module) main();

module.exports = {
    createDaemonServerOptions,
    createExecutableOrchestrator,
    runDaemon,
    main,
    parseArguments,
    SHUTDOWN_DEADLINE_MS,
};
