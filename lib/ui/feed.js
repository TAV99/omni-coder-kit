'use strict';

// Timeline feed for `omni ui` (SPEC-SQUAD-P6 §3): tails the authority ledger and
// the discussion journals read-only, and turns each record into a short,
// display-safe entry. A cursor (lines consumed per file) lets an SSE client
// resume with Last-Event-ID. Partial trailing lines are left for the next read.

const fs = require('node:fs');
const path = require('node:path');
const { bindingLine } = require('../squad/runtime-names');

const LEDGER = path.join('.omni', 'runs', 'dual-authority', 'events.ndjson');
const DISCUSSION_DIR = path.join('.omni', 'runs', 'dual-discussion');
const MAX_TEXT = 600;
const LEDGER_FIELDS = ['task_id', 'gate_id', 'phase', 'attempt', 'verdict', 'status', 'code', 'owner', 'state', 'to_state',
    'actor', 'via', 'worker', 'runtime', 'model', 'reason', 'summary', 'findings_count', 'message_id', 'to', 'recipient', 'body'];

const clip = (value, max = MAX_TEXT) => {
    const text = typeof value === 'string' ? value : JSON.stringify(value);
    return text.length > max ? `${text.slice(0, max)}…` : text;
};

// Complete lines of a file from `from` on; the trailing partial line is not consumed.
function completeLines(file, from) {
    let content;
    try { content = fs.readFileSync(file, 'utf8'); } catch { return { lines: [], count: from }; }
    const end = content.lastIndexOf('\n');
    if (end === -1) return { lines: [], count: from };
    const all = content.slice(0, end).split('\n');
    return { lines: all.slice(from), count: all.length };
}

function journalFiles(root, dir = path.join(root, DISCUSSION_DIR), depth = 0, found = []) {
    if (depth > 4) return found;
    let entries;
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return found; }
    for (const entry of entries) {
        const full = path.join(dir, entry.name);
        if (entry.isDirectory()) journalFiles(root, full, depth + 1, found);
        else if (entry.name === 'journal.jsonl') found.push(path.relative(root, full).split(path.sep).join('/'));
    }
    return found.sort();
}

function ledgerEntry(line) {
    let record;
    try { record = JSON.parse(line); } catch { return null; }
    const event = record && (record.event || record);
    if (!event || typeof event.type !== 'string') return null;
    const fields = {};
    for (const key of LEDGER_FIELDS) if (event[key] !== undefined && event[key] !== null) fields[key] = clip(event[key], 300);
    return { source: 'ledger', type: event.type, at: event.timestamp || null, sequence: event.sequence ?? null, fields };
}

// M1: a journal's first record registers both sides' bindings; envelopes name them
// only by binding_ref. Map each ref to `side · CLI · model (effort)` so the
// timeline never shows the wire roles astra/argon or the worker slot agy.
function journalSides(file) {
    const sides = new Map();
    let first;
    try {
        const content = fs.readFileSync(file, 'utf8');
        first = JSON.parse(content.slice(0, content.indexOf('\n') === -1 ? undefined : content.indexOf('\n')));
    } catch { return sides; }
    for (const binding of first?.event?.type === 'registered' && Array.isArray(first.event.bindings) ? first.event.bindings : []) {
        if (binding?.binding_ref) sides.set(binding.binding_ref, bindingLine(binding));
    }
    return sides;
}

function journalEntry(line, file, sides = new Map()) {
    let record;
    try { record = JSON.parse(line); } catch { return null; }
    const event = record && record.event;
    if (!event || typeof event !== 'object') return null;
    const envelope = event.envelope || event.response_envelope;
    const type = event.type || (event.envelope ? 'message' : event.response_envelope ? 'reply' : 'record');
    const fields = {};
    for (const key of ['completion', 'discussion_result', 'invocation_id', 'schema', 'evidence_ref']) {
        if (event[key] !== undefined) fields[key] = clip(event[key], 200);
    }
    if (type === 'registered' && Array.isArray(event.bindings)) {
        fields.body = event.bindings.map((binding) => bindingLine(binding)).filter(Boolean).join('\n');
    }
    if (envelope) {
        if (sides.has(envelope.sender_ref)) fields.from = sides.get(envelope.sender_ref);
        if (sides.has(envelope.recipient_ref)) fields.to = sides.get(envelope.recipient_ref);
        if (envelope.kind) fields.kind = clip(envelope.kind, 40);
        if (envelope.body !== undefined) fields.body = clip(envelope.body);
    }
    return { source: 'discussion', type, at: record.timestamp ? new Date(record.timestamp).toISOString() : null,
        journal: file, fields };
}

function encodeCursor(cursor) { return Buffer.from(JSON.stringify(cursor)).toString('base64url'); }

function decodeCursor(text) {
    try {
        const value = JSON.parse(Buffer.from(String(text), 'base64url').toString('utf8'));
        if (!value || typeof value !== 'object' || !Number.isSafeInteger(value.l) || value.l < 0 || typeof value.j !== 'object') return null;
        // Transcript position: a file hash and a byte offset only, never a path.
        const t = value.t && typeof value.t.k === 'string' && /^[0-9a-f]{32}$/.test(value.t.k) && Number.isSafeInteger(value.t.o) && value.t.o >= 0
            ? { k: value.t.k, o: value.t.o } : null;
        return { l: value.l, j: Object.fromEntries(Object.entries(value.j).filter(([, n]) => Number.isSafeInteger(n) && n >= 0)), ...(t ? { t } : {}) };
    } catch {
        return null;
    }
}

// New entries since `cursor` (null = from the start); each entry carries the
// cursor right after it, so a client can resume at any entry. `transcript` (P6d)
// adds the orchestrator's own conversation (lib/ui/transcript-source.js).
function readSince(projectRoot, cursor = null, { transcript = null } = {}) {
    const next = { l: cursor?.l ?? 0, j: { ...(cursor?.j || {}) }, ...(cursor?.t ? { t: cursor.t } : {}) };
    const entries = [];
    const ledger = completeLines(path.join(projectRoot, LEDGER), next.l);
    ledger.lines.forEach((line) => {
        next.l += 1;
        const entry = ledgerEntry(line);
        if (entry) entries.push({ ...entry, cursor: encodeCursor(next) });
    });
    next.l = Math.max(next.l, ledger.count);
    for (const file of journalFiles(projectRoot)) {
        const read = completeLines(path.join(projectRoot, file), next.j[file] ?? 0);
        const sides = read.lines.length ? journalSides(path.join(projectRoot, file)) : new Map();
        read.lines.forEach((line) => {
            next.j[file] = (next.j[file] ?? 0) + 1;
            const entry = journalEntry(line, file, sides);
            if (entry) entries.push({ ...entry, cursor: encodeCursor(next) });
        });
        next.j[file] = Math.max(next.j[file] ?? 0, read.count);
    }
    if (transcript) {
        const read = transcript.read(next.t || null);
        for (const { cursor: position, ...entry } of read.entries) {
            next.t = position;
            entries.push({ ...entry, cursor: encodeCursor(next) });
        }
        if (read.cursor) next.t = read.cursor;
    }
    return { entries, cursor: next };
}

module.exports = { readSince, encodeCursor, decodeCursor, journalFiles, LEDGER };
