'use strict';

// SPEC-UI-MODELS §3 (M2): a short-lived NDJSON exchange with a CLI over stdin and
// stdout, for catalog scans that need a request written to the CLI (Codex
// `app-server` JSON-RPC, Claude stream-json `list_models`). Bounded like
// runProbe: shell-free, a deadline and an output budget, and the child is
// always stopped. Never throws, except when the caller's prespawnGuard refuses.

const { spawn } = require('node:child_process');
const { childEnv } = require('../acceptance-telemetry');

// Codex rewrites its models cache at startup; stdin EOF gets this grace before a kill (Orca).
const EXIT_GRACE_MS = 1_500;

// `exchange({ write, record })` is called once with `record === null` to send the
// first request, then once per parsed stdout line. Returning anything other than
// `undefined` settles the probe with that value.
async function runLineProbe(runtime, ctx, args, exchange, { graceMs = EXIT_GRACE_MS } = {}) {
    const resolved = ctx.resolved;
    const command = resolved && resolved.found ? resolved.command : runtime.binary.name;
    const prefixArgs = resolved && resolved.found ? resolved.prefixArgs : [];
    if (ctx.prespawnGuard) await ctx.prespawnGuard(Object.freeze({ phase: 'probe', cwd: ctx.cwd, env: ctx.env, signal: ctx.signal }));
    const spawnImpl = ctx.spawnImpl || spawn;
    const maxBytes = ctx.maxOutputBytes || 64 * 1024;
    return new Promise((resolve) => {
        let child;
        let settled = false;
        let buffer = '';
        let bytes = 0;
        let stderr = '';
        let timer = null;
        const finish = (result) => {
            if (settled) return;
            settled = true;
            clearTimeout(timer);
            try { child.stdin && child.stdin.end(); } catch { /* already closed */ }
            const kill = setTimeout(() => { try { child.kill('SIGKILL'); } catch { /* gone */ } }, graceMs);
            if (typeof kill.unref === 'function') kill.unref();
            if (child && typeof child.once === 'function') child.once('close', () => clearTimeout(kill));
            resolve(result);
        };
        const fail = (code, reason) => finish({ ok: false, code, reason: String(reason).slice(0, 400), stderr: stderr.slice(-400) });
        try {
            child = spawnImpl(command, [...prefixArgs, ...args], {
                shell: false, windowsHide: true, stdio: ['pipe', 'pipe', 'pipe'],
                ...(ctx.cwd ? { cwd: ctx.cwd } : {}), env: childEnv(ctx.env), signal: ctx.signal,
            });
        } catch (error) {
            settled = true;
            return resolve({ ok: false, code: 'SQUAD_RUNTIME_PROBE_FAILED', reason: `spawn failed: ${error.message}` });
        }
        const write = (payload) => {
            try { child.stdin.write(`${JSON.stringify(payload)}\n`); } catch { /* the close handler reports it */ }
        };
        const step = (record) => {
            let value;
            try { value = exchange({ write, record }); } catch (error) { return fail('SQUAD_RUNTIME_PARSE_FAILED', error.message); }
            if (value !== undefined) finish({ ok: true, value });
        };
        timer = setTimeout(() => fail('SQUAD_RUNTIME_PROBE_TIMEOUT', 'catalog scan timed out'), ctx.timeoutMs || 15_000);
        child.on('error', (error) => fail('SQUAD_RUNTIME_PROBE_FAILED', error.message));
        child.on('close', (code) => fail('SQUAD_RUNTIME_PROBE_FAILED',
            `exited (${code}) before answering${stderr.trim() ? `: ${stderr.trim().split(/\r?\n/).slice(-2).join(' ')}` : ''}`));
        if (child.stderr) child.stderr.on('data', (chunk) => { if (stderr.length < maxBytes) stderr += String(chunk); });
        if (child.stdin && typeof child.stdin.on === 'function') child.stdin.on('error', () => { /* EPIPE: close reports it */ });
        child.stdout.on('data', (chunk) => {
            if (settled) return;
            bytes += chunk.length;
            if (bytes > maxBytes) return fail('SQUAD_RUNTIME_PARSE_FAILED', `catalog scan output exceeded ${maxBytes} bytes`);
            buffer += String(chunk);
            let index;
            while (!settled && (index = buffer.indexOf('\n')) >= 0) {
                const line = buffer.slice(0, index).trim();
                buffer = buffer.slice(index + 1);
                if (!line.startsWith('{')) continue;
                let record;
                try { record = JSON.parse(line); } catch { continue; }
                if (record && typeof record === 'object') step(record);
            }
        });
        step(null);
    });
}

module.exports = { runLineProbe, EXIT_GRACE_MS };
