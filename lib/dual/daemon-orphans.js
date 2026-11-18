'use strict';

// P8 orphaned daemon: `omni dual daemon stop` only reaches the daemon its
// discovery file names. A daemon that lost its lock and discovery (an older
// omni, or one stuck in shutdown) is invisible to it. This finds every
// `omni-daemon.js --workspace <root>` process of this workspace and stops the
// ones that are not the daemon just stopped: SIGTERM, then SIGKILL when it is
// still alive after a grace (Orca's daemon-stale-kill does the same).

const { execFileSync } = require('node:child_process');

const DAEMON_ARGS = /(?:^|[\s/\\])omni-daemon\.js\s+--workspace(?:=|\s+)(.+?)\s*$/;

// [{ pid, workspace }] of omni daemons whose workspace is one of `roots`.
function listWorkspaceDaemons(roots, { exec = execFileSync, platform = process.platform, selfPid = process.pid } = {}) {
    if (platform === 'win32') return [];
    let out;
    try {
        out = exec('ps', ['-axo', 'pid=,command='], { encoding: 'utf8', maxBuffer: 8 * 1024 * 1024 });
    } catch {
        return [];
    }
    const wanted = new Set(roots.filter(Boolean));
    const found = [];
    for (const line of String(out).split('\n')) {
        const match = /^\s*(\d+)\s+(.*)$/.exec(line);
        if (!match) continue;
        const pid = Number(match[1]);
        const args = DAEMON_ARGS.exec(match[2]);
        if (!args || pid === selfPid || !wanted.has(args[1])) continue;
        found.push({ pid, workspace: args[1] });
    }
    return found;
}

function defaultAlive(pid) {
    try { process.kill(pid, 0); return true; } catch (error) { return error.code === 'EPERM'; }
}

async function waitGone(pid, ms, { isAlive, sleep }) {
    const deadline = Date.now() + ms;
    while (isAlive(pid)) {
        if (Date.now() >= deadline) return false;
        await sleep(100);
    }
    return true;
}

// Stops every listed daemon except `exclude`; returns what happened to each.
async function stopOrphanDaemons(roots, { exclude = [], list = listWorkspaceDaemons, kill = (pid, signal) => process.kill(pid, signal),
    isAlive = defaultAlive, sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms)), graceMs = 3_000 } = {}) {
    const skip = new Set(exclude.filter(Number.isInteger));
    const results = [];
    for (const { pid } of list(roots)) {
        if (skip.has(pid)) continue;
        let signal = 'SIGTERM';
        try { kill(pid, 'SIGTERM'); } catch (error) {
            if (error.code === 'ESRCH') { results.push({ pid, signal: null, exited: true }); continue; }
            results.push({ pid, signal: null, exited: false, error: error.code || error.message });
            continue;
        }
        let exited = await waitGone(pid, graceMs, { isAlive, sleep });
        if (!exited) {
            signal = 'SIGKILL';
            try { kill(pid, 'SIGKILL'); } catch { /* gone meanwhile */ }
            exited = await waitGone(pid, 1_000, { isAlive, sleep });
        }
        results.push({ pid, signal, exited });
    }
    return results;
}

module.exports = { listWorkspaceDaemons, stopOrphanDaemons, DAEMON_ARGS };
