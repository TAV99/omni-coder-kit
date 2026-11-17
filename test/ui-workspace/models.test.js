'use strict';

// SPEC-UI-MODELS §5 (M4): the model chip, pending state, timeline rows, the
// Models view and "Runtimes & models", driven through a small fake DOM.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const load = () => import('../../lib/ui/static/workspace/models.mjs');

function fakeDoc() {
    const doc = {
        createElement(tag) {
            const node = { tagName: tag.toUpperCase(), children: [], listeners: {}, attributes: {}, className: '', title: '',
                value: '', selected: false, disabled: false, type: '', ownerDocument: doc,
                get textContent() { return this._text ?? this.children.map((c) => c.textContent).join(''); },
                set textContent(v) { this._text = v; this.children = []; },
                append(...nodes) { for (const n of nodes) { if (n.tagName === 'OPTION' && n.selected) this.value = n.value; this.children.push(n); } },
                replaceChildren(...nodes) { this._text = undefined; this.children = []; this.append(...nodes); },
                setAttribute(k, v) { this.attributes[k] = v; },
                addEventListener(name, fn) { (this.listeners[name] ||= []).push(fn); },
                click() { for (const fn of this.listeners.click || []) fn(); } };
            return node;
        },
    };
    return doc;
}
const all = (node) => [node, ...node.children.flatMap(all)];
const find = (root, pred) => all(root).find(pred);
const byText = (root, text) => find(root, (n) => n._text === text);
const settle = () => new Promise((resolve) => setImmediate(resolve));

const CHANGE = (extra) => ({ change_id: '11111111-2222-4333-8444-555555555555', role: 'worker-1', runtime: 'claude',
    from: { model: 'sonnet', effort: 'low' }, to: { model: 'opus', effort: 'high' }, status: 'pending',
    requested_at: '2026-11-17T10:00:00.000Z', ...extra });

test('chip, safe point and the change a role should still show', async () => {
    const { chipText, safePointText, roleChange } = await load();
    assert.equal(chipText({ cli: 'Codex', runtime: 'codex', model: 'gpt-6.1-sol', effort: 'high' }), 'Codex · gpt-6.1-sol · high');
    assert.equal(chipText({ runtime: 'agy', model: 'gemini-3.8-flash-high' }), 'agy · gemini-3.8-flash-high');
    assert.deepEqual(['orchestrator', 'reviewer', 'worker-2'].map(safePointText), ['áp dụng khi orchestrator xong lượt hiện tại',
        'áp dụng ở lần review tiếp theo', 'áp dụng ở attempt tiếp theo của worker-2']);
    assert.equal(roleChange([CHANGE()], 'worker-1').text, '→ opus (high) · áp dụng ở attempt tiếp theo của worker-1');
    assert.equal(roleChange([CHANGE()], 'reviewer'), null);
    assert.match(roleChange([CHANGE({ status: 'failed', error: 'claude does not list opus' })], 'worker-1').text, /không đổi được sang opus: claude does not list opus/);
    assert.equal(roleChange([CHANGE({ status: 'applied' })], 'worker-1'), null, 'an applied change is just the new chip');
});

test('timeline rows for a request and its outcome, merged by time without moving feed rows', async () => {
    const { changeEvents, mergeByTime } = await load();
    const rows = changeEvents([CHANGE({ status: 'applied', settled_at: '2026-11-17T10:05:00.000Z', applied_to: { task_id: 'LANDING-4', attempt: 2 } }),
        CHANGE({ change_id: 'x', role: 'orchestrator', from: { model: 'gpt-6.1-sol' }, to: { model: 'gpt-6-astra', effort: 'xhigh' },
            status: 'applied', requested_at: '2026-11-17T10:01:00.000Z', settled_at: '2026-11-17T10:02:00.000Z', applied_to: { resumed_session: 's' } })]);
    assert.deepEqual(rows.map((r) => r.title), ['Yêu cầu đổi model', 'Đã đổi model', 'Yêu cầu đổi model', 'Đã đổi model']);
    assert.equal(rows[0].message, 'worker-1: sonnet (low) → opus (high) · áp dụng ở attempt tiếp theo của worker-1');
    assert.equal(rows[1].message, 'worker-1: opus (high) · từ LANDING-4 attempt 2');
    assert.equal(rows[3].message, 'orchestrator: gpt-6-astra (xhigh) · resume cùng cuộc hội thoại');
    const feed = [{ title: 'a', timestamp: '2026-11-17T09:59:00Z' }, { title: 'b', timestamp: '2026-11-17T10:03:00Z' }, { title: 'c' }];
    assert.deepEqual(mergeByTime(feed, rows).map((r) => r.title), ['a', 'Yêu cầu đổi model', 'Yêu cầu đổi model', 'Đã đổi model',
        'b', 'c', 'Đã đổi model']);
});

test('sidebar roles: the chip opens the Models view; a waiting change shows under it', async () => {
    const { renderRoles } = await import('../../lib/ui/static/workspace/app.mjs');
    const doc = fakeDoc();
    const container = doc.createElement('div');
    const opened = [];
    renderRoles(doc, container, [{ id: 'orchestrator', runtime: 'codex', cli: 'Codex', model: 'gpt-6.1-sol', effort: 'high' },
        { id: 'worker-1', runtime: 'claude', cli: 'Claude Code', model: 'sonnet', effort: 'low' }], [],
    { changes: [CHANGE()], onChip: (id) => opened.push(id) });
    const chip = byText(container, 'Claude Code · sonnet · low');
    assert.equal(chip.tagName, 'BUTTON');
    chip.click();
    assert.deepEqual(opened, ['worker-1']);
    assert.ok(byText(container, '→ opus (high) · áp dụng ở attempt tiếp theo của worker-1'));
    // without a handler the chip is plain text, as before M4
    const plain = doc.createElement('div');
    renderRoles(doc, plain, [{ id: 'orchestrator', runtime: 'codex', model: 'gpt-6.1-sol' }], []);
    assert.equal(byText(plain, 'codex · gpt-6.1-sol').tagName, 'SMALL');
});

const CATALOG = { runtimes: [
    { id: 'claude', label: 'Claude Code', ready: true, version: '2.1.322', auth: 'authenticated', found: true, efforts: ['low', 'medium', 'high', 'xhigh', 'max'],
        catalog: { ok: true, source: 'list_models', scanned_at: '2026-11-17T08:00:00.000Z', stale: false, error: null },
        models: [{ id: 'sonnet', label: 'Sonnet 5.5', resolvedModel: 'claude-sonnet-5-5', efforts: ['low', 'high'] },
            { id: 'opus', label: 'Opus 5.5', resolvedModel: 'claude-opus-5-5', efforts: ['low', 'high', 'max'], isDefault: true }] },
    { id: 'codex', label: 'Codex', ready: true, version: '0.169.0', auth: 'authenticated', found: true, efforts: ['low', 'high'],
        catalog: { ok: true, source: 'cache', scanned_at: '2026-11-16T08:00:00.000Z', stale: true, error: 'codex app-server: timed out' },
        models: [{ id: 'gpt-reserve', label: 'GPT-Reserve', hidden: true, efforts: null }] },
] };

test('Models view: lists only the scanned models of the role CLI and requests a change with its effort', async () => {
    const { mountModelsPanel, catalogLine, localTime } = await load();
    const doc = fakeDoc();
    const container = doc.createElement('div');
    const calls = [];
    let state = { roles: [{ id: 'orchestrator', runtime: 'codex', cli: 'Codex', model: 'gpt-6.1-sol', effort: 'high' },
        { id: 'worker-1', runtime: 'claude', cli: 'Claude Code', model: 'sonnet', effort: 'low' }], binding_changes: [] };
    const api = {
        catalog: async (refresh) => { calls.push(['catalog', refresh]); return CATALOG; },
        requestChange: async (body) => { calls.push(['request', body]); state = { ...state, binding_changes: [CHANGE()] }; return CHANGE(); },
        cancelChange: async (id) => { calls.push(['cancel', id]); state = { ...state, binding_changes: [CHANGE({ status: 'cancelled' })] }; },
    };
    let changed = 0;
    const panel = mountModelsPanel({ doc, container, api, getState: () => state, roleId: 'worker-1', onChanged: () => { changed += 1; panel.update(); } });
    await settle();
    assert.ok(byText(container, 'worker-1 · Claude Code · sonnet · low'));
    assert.ok(byText(container, 'Opus 5.5'));
    assert.ok(byText(container, 'opus → claude-opus-5-5'));
    assert.ok(byText(container, 'mặc định'));
    assert.equal(byText(container, 'GPT-Reserve'), undefined, 'another CLI\'s models are not offered');
    const rows = all(container).filter((n) => n.className.startsWith('os-model-row'));
    assert.equal(rows.length, 2);
    const [opusName, opusEffort, opusApply] = rows[1].children;
    assert.ok(opusName);
    assert.deepEqual(opusEffort.children.map((o) => o.value), ['low', 'high', 'max']);
    opusEffort.value = 'max';
    opusApply.click();
    await settle();
    assert.deepEqual(calls.find((c) => c[0] === 'request')[1], { role: 'worker-1', model: 'opus', effort: 'max' });
    assert.equal(changed, 1);
    assert.ok(byText(container, '→ opus (high) · áp dụng ở attempt tiếp theo của worker-1'));
    byText(container, 'Huỷ').click();
    await settle();
    assert.deepEqual(calls.find((c) => c[0] === 'cancel'), ['cancel', '11111111-2222-4333-8444-555555555555']);

    // Runtimes & models: version, login, source, scan time; a stale scan says why; Quét lại rescans.
    assert.equal(catalogLine(CATALOG.runtimes[0]), `Claude Code 2.1.322 · đã đăng nhập · nguồn list_models · quét ${localTime('2026-11-17T08:00:00.000Z')} · 2 model`);
    assert.match(localTime('2026-11-17T08:00:00.000Z'), /^2026-11-1[78] \d\d:00$/);
    assert.ok(byText(container, '⚠ codex app-server: timed out'));
    byText(container, 'Quét lại').click();
    await settle();
    assert.deepEqual(calls.filter((c) => c[0] === 'catalog').map((c) => c[1]), [false, true]);

    // the orchestrator's hidden Codex model shows with its badge
    panel.select('orchestrator');
    assert.ok(byText(container, 'GPT-Reserve'));
    assert.ok(byText(container, 'ẩn'));
    assert.ok(byText(container, '⚠ dùng bản quét cũ: codex app-server: timed out'));
    panel.dispose();
});

test('no hard-coded default models are left in the page or the single launcher', () => {
    const root = path.join(__dirname, '..', '..', 'lib', 'ui');
    for (const file of ['static/workspace/binding-editor.mjs', 'static/workspace/setup.mjs', 'single-session.js', 'static/workspace/models.mjs']) {
        const text = fs.readFileSync(path.join(root, file), 'utf8');
        assert.doesNotMatch(text, /gpt-4o|gemini-1\.5|claude-3-5/, file);
        if (!file.endsWith('binding-editor.mjs')) assert.doesNotMatch(text, /innerHTML|outerHTML|insertAdjacentHTML/, file);
    }
});

// The Role Binding editor's Model field is a list of the chosen CLI's scanned
// models, not free text: Codex with `opus` cannot be picked.
test('binding editor: models come from the chosen CLI scan, efforts from the chosen model', async () => {
    const { editorChoices, keptEffort } = await import('../../lib/ui/static/workspace/binding-editor.mjs');
    assert.equal(editorChoices(CATALOG, { runtime: '' }).state, 'no-runtime');
    assert.equal(editorChoices(null, { runtime: 'claude' }).state, 'loading');
    assert.equal(editorChoices(CATALOG, { runtime: 'agy' }).state, 'unknown-runtime');
    const claude = editorChoices(CATALOG, { runtime: 'claude', model: 'opus', effort: 'max' });
    assert.deepEqual(claude.models.map((m) => m.value), ['sonnet', 'opus']);
    assert.equal(claude.models[1].label, 'Opus 5.5 · opus → claude-opus-5-5');
    assert.deepEqual(claude.efforts, ['low', 'high', 'max']);
    // Codex never offers opus; a slot that still says opus is shown as not in Codex's scan.
    const codex = editorChoices(CATALOG, { runtime: 'codex', model: 'opus' });
    assert.deepEqual(codex.models.map((m) => [m.value, Boolean(m.stale)]), [['opus', true], ['gpt-reserve', false]]);
    assert.equal(codex.models[0].label, 'opus (không có trong bản quét của Codex)');
    assert.deepEqual(codex.efforts, [], 'no effort list for a model the CLI does not list');
    // a model without its own effort list takes the CLI's
    assert.deepEqual(editorChoices(CATALOG, { runtime: 'codex', model: 'gpt-reserve' }).efforts, ['low', 'high']);
    // switching sonnet(low) → opus keeps low; opus(max) → sonnet drops max
    assert.equal(keptEffort(editorChoices(CATALOG, { runtime: 'claude', model: 'opus' }), 'low'), 'low');
    assert.equal(keptEffort(editorChoices(CATALOG, { runtime: 'claude', model: 'sonnet' }), 'max'), undefined);
    const notReady = { runtimes: [{ ...CATALOG.runtimes[0], ready: false, auth: 'unauthenticated' }] };
    assert.equal(editorChoices(notReady, { runtime: 'claude' }).problem, 'Claude Code chưa sẵn sàng (unauthenticated)');
    const source = fs.readFileSync(path.join(__dirname, '..', '..', 'lib', 'ui', 'static', 'workspace', 'binding-editor.mjs'), 'utf8');
    assert.doesNotMatch(source, /os-input-model|Nhập tên model/, 'no free-text model field');
    assert.equal((source.match(/innerHTML/g) || []).length, 1, 'only the static template uses innerHTML');
});
