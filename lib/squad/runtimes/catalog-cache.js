'use strict';

// SPEC-UI-MODELS §3 (M2): the model catalog each CLI last listed, kept per
// runtime in `~/.omni/catalog/<runtime>.json`. A probe that asks for a catalog
// (`ctx.catalog`, omni ui) reads it while it is fresh: same CLI version, younger
// than 24 h and no "Quét lại". Otherwise it rescans; a failed or weaker rescan
// keeps the last real scan and says why.

const crypto = require('node:crypto');
const path = require('node:path');

const MAX_AGE_MS = 24 * 60 * 60 * 1000;
const MAX_FILE_BYTES = 1024 * 1024;
// A fallback answer never replaces a cached real scan.
const WEAK_SOURCES = new Set(['static', 'none']);

function catalogDir(ctx) {
    const dir = ctx.catalog && typeof ctx.catalog.dir === 'string' ? ctx.catalog.dir : null;
    return dir || path.join(ctx.homedir, '.omni', 'catalog');
}

function readCatalog(file, fsImpl) {
    try {
        if (fsImpl.statSync(file).size > MAX_FILE_BYTES) return null;
        const value = JSON.parse(fsImpl.readFileSync(file, 'utf8'));
        return value && value.schema_version === 1 && Array.isArray(value.models) && typeof value.scanned_at === 'string'
            ? value : null;
    } catch {
        return null;
    }
}

function writeCatalog(file, value, fsImpl) {
    try {
        fsImpl.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
        const temp = `${file}.${crypto.randomUUID()}.tmp`;
        try {
            fsImpl.writeFileSync(temp, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600, flag: 'wx' });
            fsImpl.renameSync(temp, file);
        } finally {
            try { fsImpl.unlinkSync(temp); } catch { /* renamed */ }
        }
        return null;
    } catch (error) {
        return error.message;
    }
}

// What a caller sees: hidden rows only when asked, plus where the list came from.
function present(stored, ctx, extra = {}) {
    return {
        ok: true,
        source: stored.source,
        models: stored.models.filter((m) => !m.hidden || ctx.includeHidden === true),
        ...(stored.fullIdPrefix ? { fullIdPrefix: stored.fullIdPrefix } : {}),
        ...(stored.note ? { note: stored.note } : {}),
        scanned_at: stored.scanned_at,
        cli_version: stored.cli_version,
        ...extra,
    };
}

async function cachedListModels(runtime, ctx, cliVersion) {
    const opts = ctx.catalog || {};
    const now = typeof opts.now === 'function' ? opts.now() : Date.now();
    const maxAgeMs = Number.isFinite(opts.maxAgeMs) ? opts.maxAgeMs : MAX_AGE_MS;
    const file = path.join(catalogDir(ctx), `${runtime.id}.json`);
    const stored = readCatalog(file, ctx.fsImpl);
    const age = stored ? now - Date.parse(stored.scanned_at) : Infinity;
    if (stored && opts.refresh !== true && stored.cli_version === cliVersion && age >= 0 && age < maxAgeMs) {
        return present(stored, ctx, { cached: true });
    }
    const live = await runtime.listModels({ ...ctx, includeHidden: true });
    const real = live.ok && !WEAK_SOURCES.has(live.source) && Array.isArray(live.models) && live.models.length > 0;
    if (real) {
        const next = {
            schema_version: 1,
            runtime: runtime.id,
            cli_version: cliVersion,
            scanned_at: new Date(now).toISOString(),
            source: live.source,
            models: live.models,
            ...(live.fullIdPrefix ? { fullIdPrefix: live.fullIdPrefix } : {}),
            ...(live.note ? { note: live.note } : {}),
        };
        const writeError = writeCatalog(file, next, ctx.fsImpl);
        return present(next, ctx, { cached: false, ...(writeError ? { cache_error: writeError } : {}) });
    }
    if (stored) {
        const why = live.ok ? (live.note || `chỉ có danh sách ${live.source}`) : live.reason;
        return present(stored, ctx, { cached: true, stale: true, scan_error: String(why || 'scan failed').slice(0, 400) });
    }
    return live;
}

module.exports = { cachedListModels, catalogDir, readCatalog, MAX_AGE_MS };
