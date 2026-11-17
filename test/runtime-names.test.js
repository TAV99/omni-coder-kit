'use strict';
// SPEC-UI-MODELS M1: one naming for who runs what; no wire roles or slot names in view.
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { cliLabel, sideLabel, roleLine, bindingLine } = require('../lib/squad/runtime-names');
const { validateBinding, bindingRef } = require('../lib/dual/discussion/contracts');

const binding = (extra = {}) => ({ schema_version: 1, provider: 'agy', model: 'sonnet', effort: 'low', conversation_id: 'conv-1',
    role: 'argon', session_id: 'session-1', task_id: 'TASK-1', plan_revision: 1, snapshot_sha256: 'a'.repeat(64), ...extra });

test('roles read role · CLI · model (effort), with an alias resolution when it adds information', () => {
    assert.equal(cliLabel('codex'), 'Codex');
    assert.equal(cliLabel('claude'), 'Claude Code');
    assert.equal(cliLabel('agy'), 'Antigravity CLI');
    assert.equal(roleLine({ role: 'orchestrator', runtime: 'codex', model: 'gpt-6.1-sol', effort: 'high' }),
        'orchestrator · Codex · gpt-6.1-sol (high)');
    assert.equal(roleLine({ role: 'worker-1', runtime: 'claude', model: 'sonnet', effort: 'low', resolvedModel: 'claude-sonnet-5-5' }),
        'worker-1 · Claude Code · sonnet → claude-sonnet-5-5 (low)');
    assert.equal(roleLine({ role: 'reviewer', runtime: 'codex', model: 'gpt-6.1-sol', resolvedModel: 'gpt-6.1-sol' }),
        'reviewer · Codex · gpt-6.1-sol');
});

test('discussion sides never show the wire roles astra/argon', () => {
    assert.equal(sideLabel('astra'), 'orchestrator-side');
    assert.equal(sideLabel('argon'), 'worker-side');
    const line = bindingLine(binding({ runtime: 'claude' }));
    assert.equal(line, 'worker-side · Claude Code · sonnet (low)');
    assert.doesNotMatch(line, /astra|argon|\bagy\b/);
});

test('a binding records its real CLI; one written before M1 still validates and keeps its ref', () => {
    const modern = validateBinding(binding({ runtime: 'claude' }));
    assert.equal(modern.runtime, 'claude');
    assert.equal(modern.provider, 'agy', 'provider stays the adapter slot');
    const legacy = binding();
    assert.equal('runtime' in validateBinding(legacy), false);
    assert.equal(bindingRef(legacy), bindingRef({ ...legacy }), 'legacy refs are unchanged');
    assert.notEqual(bindingRef(binding({ runtime: 'claude' })), bindingRef(legacy));
    assert.equal(bindingLine(legacy), 'worker-side · Antigravity CLI · sonnet (low)', 'legacy falls back to the slot');
    assert.throws(() => validateBinding(binding({ runtime: 'Bad Runtime!' })));
});

test('the timeline labels discussion messages with true side names', (t) => {
    const { readSince } = require('../lib/ui/feed');
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'omni-feed-names-'));
    t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    const dir = path.join(root, '.omni', 'runs', 'dual-discussion', 'isolated', 'x');
    fs.mkdirSync(dir, { recursive: true });
    const asking = { ...binding({ provider: 'codex', runtime: 'codex', model: 'gpt-6.1-sol', effort: 'medium', role: 'astra' }), binding_ref: 'ref-a' };
    const answering = { ...binding({ runtime: 'claude' }), binding_ref: 'ref-b' };
    const lines = [
        { event: { type: 'registered', bindings: [asking, answering] }, timestamp: 1 },
        { event: { type: 'received', envelope: { kind: 'question', body: 'Scout the task', sender_ref: 'ref-a', recipient_ref: 'ref-b' } }, timestamp: 2 },
    ];
    fs.writeFileSync(path.join(dir, 'journal.jsonl'), lines.map((line) => JSON.stringify(line)).join('\n') + '\n');
    const { entries } = readSince(root, null);
    const discussion = entries.filter((entry) => entry.source === 'discussion');
    assert.equal(discussion[0].fields.body, 'orchestrator-side · Codex · gpt-6.1-sol (medium)\nworker-side · Claude Code · sonnet (low)');
    assert.equal(discussion[1].fields.from, 'orchestrator-side · Codex · gpt-6.1-sol (medium)');
    assert.equal(discussion[1].fields.to, 'worker-side · Claude Code · sonnet (low)');
    for (const entry of discussion) assert.doesNotMatch(JSON.stringify(entry.fields), /astra|argon/);
});
