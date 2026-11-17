'use strict';

// SPEC-UI-MODELS §3 (M2): the real model catalog of each CLI, scanned without a
// model turn, cached per CLI version, and the model a turn actually ran.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { EventEmitter } = require('node:events');
const codex = require('../lib/squad/runtimes/codex');
const claude = require('../lib/squad/runtimes/claude');
const { probeContext } = require('../lib/squad/runtimes/contract');
const { cachedListModels } = require('../lib/squad/runtimes/catalog-cache');
const { createRegistry } = require('../lib/squad/runtimes/registry');

const FIXTURES = path.join(__dirname, 'fixtures', 'catalog');
const codexPage = JSON.parse(fs.readFileSync(path.join(FIXTURES, 'codex-model-list.json'), 'utf8'));
const claudeLine = fs.readFileSync(path.join(FIXTURES, 'claude-list-models.jsonl'), 'utf8').trim();

function tempHome(t) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-catalog-'));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    return dir;
}

// A child that answers each NDJSON request written to its stdin through `answer`;
// a child spawned with stdin ignored gets `oneShot` (runProbe's bounded spawn).
function scriptedSpawn({ answer = () => [], oneShot = () => ({}) } = {}) {
    const calls = [];
    const impl = (command, args, options) => {
        const lines = [];
        calls.push({ command, args, options, lines });
        const child = new EventEmitter();
        child.stdout = new EventEmitter();
        child.stderr = new EventEmitter();
        child.pid = 4242;
        let closed = false;
        const close = (code, signal = null) => {
            if (closed) return;
            closed = true;
            child.emit('close', code, signal);
        };
        child.kill = (signal) => { setImmediate(() => close(null, signal || 'SIGTERM')); return true; };
        if (options.stdio && options.stdio[0] === 'pipe') {
            child.stdin = {
                on() {},
                write(chunk) {
                    for (const text of String(chunk).split('\n').filter(Boolean)) {
                        const request = JSON.parse(text);
                        lines.push(request);
                        const reply = answer(request, args);
                        if (reply === 'exit') { setImmediate(() => close(1)); continue; }
                        for (const out of reply) setImmediate(() => child.stdout.emit('data', Buffer.from(`${out}\n`)));
                    }
                    return true;
                },
                end() { setImmediate(() => close(0)); },
            };
        } else {
            const result = oneShot(args) || {};
            setImmediate(() => {
                if (result.stdout) child.stdout.emit('data', Buffer.from(result.stdout));
                close(result.code ?? 0);
            });
        }
        return child;
    };
    impl.calls = calls;
    return impl;
}

const resolved = (command) => ({ found: true, command, prefixArgs: [], path: command, source: 'candidate' });
const ctxFor = (runtime, spawnImpl, home, extra = {}) => probeContext({
    platform: 'linux', homedir: home, env: {}, resolved: resolved(`/bin/${runtime}`), spawnImpl, ...extra,
});

// codex app-server: initialize → initialized → model/list (paged).
function appServer({ pages = [codexPage], fail = false } = {}) {
    let page = 0;
    return (request) => {
        if (fail) return 'exit';
        if (request.method === 'initialize') return [JSON.stringify({ id: request.id, result: { userAgent: 'x' } })];
        if (request.method === 'model/list') {
            const result = pages[page++];
            return [JSON.stringify({ method: 'remoteControl/status/changed', params: {} }), JSON.stringify({ id: request.id, result })];
        }
        return [];
    };
}

test('codex: the live app-server listing is read with hidden rows marked, paged, read-only', async (t) => {
    const home = tempHome(t);
    const first = { data: codexPage.data.slice(0, 4), nextCursor: 'p2' };
    const second = { data: codexPage.data.slice(4), nextCursor: null };
    const spawnImpl = scriptedSpawn({ answer: appServer({ pages: [first, second] }) });
    const listed = await codex.listModels(ctxFor('codex', spawnImpl, home, { catalog: {} }));
    assert.equal(listed.source, 'app-server');
    assert.deepEqual(spawnImpl.calls[0].args, ['-c', 'approval_policy=never', '-c', 'features.plugins=false',
        '-s', 'read-only', '-a', 'never', 'app-server']);
    const methods = spawnImpl.calls[0].lines.map((l) => l.method);
    assert.deepEqual(methods, ['initialize', 'initialized', 'model/list', 'model/list']);
    assert.equal(spawnImpl.calls[0].lines[3].params.cursor, 'p2');
    assert.equal(spawnImpl.calls[0].lines[2].params.includeHidden, true);
    // hidden rows (gpt-reserve, codex-auto-review) only when asked
    assert.ok(!listed.models.some((m) => m.id === 'gpt-reserve'));
    const sol = listed.models.find((m) => m.id === 'gpt-6.1-sol');
    assert.deepEqual([sol.label, sol.defaultEffort, sol.isDefault], ['GPT-6.1-Sol', 'low', true]);
    assert.ok(sol.efforts.includes('xhigh'));
    assert.ok(listed.models.some((m) => m.id === 'gpt-6-astra'));
    const all = await codex.listModels(ctxFor('codex', scriptedSpawn({ answer: appServer() }), home, { catalog: {}, includeHidden: true }));
    assert.equal(all.models.find((m) => m.id === 'gpt-reserve').hidden, true);
});

test('codex: a failed app-server falls back to models_cache.json and says why; no catalog keeps the fast path', async (t) => {
    const home = tempHome(t);
    fs.mkdirSync(path.join(home, '.codex'));
    fs.writeFileSync(path.join(home, '.codex', 'models_cache.json'), JSON.stringify({ models: [
        { slug: 'gpt-6-sol', display_name: 'GPT-6-Sol', visibility: 'list' },
        { slug: 'gpt-reserve', display_name: 'GPT-Reserve', visibility: 'hide' },
    ] }));
    const failing = scriptedSpawn({ answer: appServer({ fail: true }) });
    const listed = await codex.listModels(ctxFor('codex', failing, home, { catalog: {} }));
    assert.equal(listed.source, 'cache');
    assert.deepEqual(listed.models.map((m) => m.id), ['gpt-6-sol']);
    assert.match(listed.note, /codex app-server/);
    const none = scriptedSpawn();
    const fast = await codex.listModels(ctxFor('codex', none, home));
    assert.equal(fast.source, 'cache');
    assert.equal(none.calls.length, 0, 'without ctx.catalog no app-server is started');
});

test('claude: list_models gives the picker with aliases resolved, no default row, no user message', async (t) => {
    const home = tempHome(t);
    const spawnImpl = scriptedSpawn({ answer: (request) => (request.type === 'control_request' ? [claudeLine] : []) });
    const listed = await claude.listModels(ctxFor('claude', spawnImpl, home, { catalog: {} }));
    assert.equal(listed.source, 'list_models');
    assert.deepEqual(spawnImpl.calls[0].args.slice(0, 6), ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose']);
    assert.deepEqual(spawnImpl.calls[0].lines.map((l) => l.type), ['control_request'], 'only the control request is written');
    assert.ok(!listed.models.some((m) => m.id === 'default'));
    const sonnet = listed.models.find((m) => m.id === 'sonnet');
    assert.deepEqual([sonnet.label, sonnet.resolvedModel], ['Sonnet 5.5', 'claude-sonnet-5-5']);
    assert.deepEqual(sonnet.efforts, ['low', 'medium', 'high', 'xhigh', 'max']);
    assert.equal(listed.models.find((m) => m.id === 'opus').isDefault, true);
    assert.equal(sonnet.isDefault, undefined);
    assert.equal(listed.models.find((m) => m.id === 'claude-haiku-4-5-20251001').efforts, null);
    assert.equal(listed.fullIdPrefix, 'claude-');
});

test('claude: an error answer falls back to the /model aliases', async (t) => {
    const home = tempHome(t);
    const errorLine = JSON.stringify({ type: 'control_response', response: { subtype: 'error', request_id: 'omni-list-models', error: 'unknown' } });
    const spawnImpl = scriptedSpawn({
        answer: () => [errorLine],
        oneShot: () => ({ stdout: JSON.stringify({ type: 'result', result: 'Available: fable, opus, sonnet, haiku, or a full model ID.' }) }),
    });
    const listed = await claude.listModels(ctxFor('claude', spawnImpl, home, { catalog: {} }));
    assert.equal(listed.source, 'cli');
    assert.deepEqual(listed.models.map((m) => m.id), ['fable', 'opus', 'sonnet', 'haiku']);
    assert.match(listed.note, /list_models/);
});

test('claude: a turn records the model that did most of the work', () => {
    const stdout = JSON.stringify({ type: 'result', subtype: 'success', is_error: false, result: '{}', session_id: 's1',
        modelUsage: { 'claude-haiku-5-5': { outputTokens: 40 }, 'claude-sonnet-5-5': { outputTokens: 17572 } } });
    assert.equal(claude.parseResult({ exitCode: 0, stdout, stderr: '' }).resolvedModel, 'claude-sonnet-5-5');
    const without = JSON.stringify({ type: 'result', subtype: 'success', is_error: false, result: '{}' });
    assert.equal('resolvedModel' in claude.parseResult({ exitCode: 0, stdout: without, stderr: '' }), false);
});

// A minimal runtime whose listModels answers from a queue.
function stubRuntime(answers) {
    const runtime = { id: 'codex', calls: 0, async listModels() { runtime.calls += 1; return answers.shift(); } };
    return runtime;
}
const scan = (models, source = 'app-server') => ({ ok: true, source, models });
const M = (id, extra = {}) => ({ id, label: id, family: 'openai', efforts: null, defaultEffort: null, ...extra });

test('catalog cache: fresh while version and age hold; rescans on version, age or Quét lại', async (t) => {
    const home = tempHome(t);
    let now = Date.parse('2026-11-17T00:00:00Z');
    const ctx = (catalog = {}) => probeContext({ homedir: home, catalog: { now: () => now, ...catalog } });
    const runtime = stubRuntime([scan([M('a'), M('h', { hidden: true })]), scan([M('b')]), scan([M('c')]), scan([M('d')])]);

    const first = await cachedListModels(runtime, ctx(), '0.169.0');
    assert.deepEqual([first.cached, first.source, first.models.map((m) => m.id)], [false, 'app-server', ['a']]);
    const file = path.join(home, '.omni', 'catalog', 'codex.json');
    const stored = JSON.parse(fs.readFileSync(file, 'utf8'));
    assert.deepEqual([stored.cli_version, stored.scanned_at, stored.models.length], ['0.169.0', '2026-11-17T00:00:00.000Z', 2]);
    assert.equal(fs.statSync(file).mode & 0o777, 0o600);

    now += 60 * 60 * 1000;
    const again = await cachedListModels(runtime, ctx(), '0.169.0');
    assert.deepEqual([again.cached, runtime.calls], [true, 1]);
    assert.deepEqual((await cachedListModels(runtime, probeContext({ homedir: home, includeHidden: true,
        catalog: { now: () => now } }), '0.169.0')).models.map((m) => m.id), ['a', 'h']);

    assert.deepEqual((await cachedListModels(runtime, ctx(), '0.170.0')).models.map((m) => m.id), ['b'], 'new CLI version rescans');
    now += 25 * 60 * 60 * 1000;
    assert.deepEqual((await cachedListModels(runtime, ctx(), '0.170.0')).models.map((m) => m.id), ['c'], 'older than 24 h rescans');
    assert.deepEqual((await cachedListModels(runtime, ctx({ refresh: true }), '0.170.0')).models.map((m) => m.id), ['d'], 'Quét lại rescans');
    assert.equal(runtime.calls, 4);
});

test('catalog cache: a failed or weaker rescan keeps the last real scan and says why', async (t) => {
    const home = tempHome(t);
    const ctx = (catalog = {}) => probeContext({ homedir: home, catalog });
    const runtime = stubRuntime([
        scan([M('a')]),
        { ok: false, code: 'SQUAD_RUNTIME_PROBE_TIMEOUT', reason: 'catalog scan timed out' },
        scan([M('fable'), M('opus')], 'static'),
    ]);
    await cachedListModels(runtime, ctx(), '1');
    const failed = await cachedListModels(runtime, ctx({ refresh: true }), '1');
    assert.deepEqual([failed.ok, failed.stale, failed.scan_error, failed.models.map((m) => m.id)],
        [true, true, 'catalog scan timed out', ['a']]);
    const weak = await cachedListModels(runtime, ctx({ refresh: true }), '1');
    assert.deepEqual([weak.stale, weak.source, weak.models.map((m) => m.id)], [true, 'app-server', ['a']]);
    // no cache yet: the failure itself is returned
    const empty = tempHome(t);
    const lone = stubRuntime([{ ok: false, code: 'X', reason: 'nope' }]);
    assert.equal((await cachedListModels(lone, probeContext({ homedir: empty, catalog: {} }), '1')).ok, false);
    assert.equal(fs.existsSync(path.join(empty, '.omni', 'catalog', 'codex.json')), false);
});

test('registry: a probe asking for the catalog goes through the cache in the given directory', async (t) => {
    const home = tempHome(t);
    const dir = path.join(home, 'cat');
    const runtime = {
        id: 'codex', displayName: 'Codex', binary: { name: 'codex', envOverride: 'OMNI_CODEX_PATH' },
        capabilities: { interactive: false, mcp: false, hooks: false, headless: false, write: false, resume: false,
            structuredOutput: false, transcript: false, sandbox: false, usage: false, multiModel: true },
        efforts: null,
        detect: async () => ({ found: true, command: '/bin/codex', prefixArgs: [] }),
        version: async () => ({ ok: true, version: '9.9.9' }),
        authStatus: async () => ({ state: 'authenticated' }),
        listModels: async (ctx) => scan([M(ctx.catalog ? 'live' : 'plain')]),
        buildHeadless: () => null,
        permissionFlags: () => [],
    };
    const registry = createRegistry({ runtimes: [runtime] });
    const [report] = await registry.probeAll({ catalog: { dir } });
    assert.deepEqual([report.ready, report.models.models.map((m) => m.id), report.models.cli_version], [true, ['live'], '9.9.9']);
    assert.ok(fs.existsSync(path.join(dir, 'codex.json')));
    const [plain] = await registry.probeAll({});
    assert.deepEqual(plain.models.models.map((m) => m.id), ['plain']);
});
