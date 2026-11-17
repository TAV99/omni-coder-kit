// SPEC-UI-MODELS §5 (M4): models in omni ui. Each role's chip shows CLI · model ·
// effort and any change waiting for its safe point; the Models view lists only
// the models its CLI's scan found and requests a change; "Runtimes & models"
// shows per CLI its version, login, catalog source and scan time. Everything
// from the server is shown with textContent only.

const SAFE_POINT = {
    orchestrator: 'áp dụng khi orchestrator xong lượt hiện tại',
    reviewer: 'áp dụng ở lần review tiếp theo',
};

export function safePointText(role) {
    return SAFE_POINT[role] || `áp dụng ở attempt tiếp theo của ${role}`;
}

const modelText = (to = {}) => `${to.model}${to.effort ? ` (${to.effort})` : ''}`;

// The chip text: `Codex · gpt-6.1-sol · high`.
export function chipText(role) {
    return [role.cli || role.runtime, role.model, role.effort].filter(Boolean).join(' · ');
}

// The newest change of a role that the person should still see: waiting, or failed.
export function roleChange(changes = [], roleId) {
    const mine = changes.filter((c) => c.role === roleId);
    const latest = mine.at(-1);
    if (!latest) return null;
    if (latest.status === 'pending') return { kind: 'pending', change: latest, text: `→ ${modelText(latest.to)} · ${safePointText(roleId)}` };
    if (latest.status === 'failed') return { kind: 'failed', change: latest, text: `⚠ không đổi được sang ${latest.to.model}: ${latest.error || 'lỗi'}` };
    return null;
}

const STATUS_TITLE = { pending: 'Yêu cầu đổi model', applied: 'Đã đổi model', failed: 'Không đổi được model',
    cancelled: 'Đã huỷ đổi model', superseded: 'Yêu cầu đổi model bị thay' };

// Timeline rows for requested and settled changes.
export function changeEvents(changes = []) {
    const rows = [];
    for (const c of changes) {
        rows.push({ sender: 'Bạn', target: c.role, timestamp: c.requested_at, title: STATUS_TITLE.pending,
            message: `${c.role}: ${modelText(c.from)} → ${modelText(c.to)} · ${safePointText(c.role)}${c.reason ? `\n${c.reason}` : ''}` });
        if (c.status !== 'pending' && c.settled_at) {
            const where = c.applied_to?.task_id ? ` · từ ${c.applied_to.task_id} attempt ${c.applied_to.attempt}`
                : c.applied_to?.resumed_session ? ' · resume cùng cuộc hội thoại' : c.applied_to?.next_start ? ' · ở lần khởi động tới'
                    : c.applied_to?.review_of ? ` · từ review ${c.applied_to.review_of}` : '';
            rows.push({ sender: 'omni', target: c.role, timestamp: c.settled_at, title: STATUS_TITLE[c.status] || c.status,
                message: `${c.role}: ${modelText(c.to)}${where}${c.error ? `\n${c.error}` : ''}` });
        }
    }
    return rows;
}

// Inserts timestamped rows into the feed's own order; feed rows never move.
export function mergeByTime(events = [], extra = []) {
    const rows = [...extra].sort((a, b) => String(a.timestamp).localeCompare(String(b.timestamp)));
    const out = [];
    let i = 0;
    for (const event of events) {
        while (i < rows.length && event.timestamp && String(rows[i].timestamp) < String(event.timestamp)) out.push(rows[i++]);
        out.push(event);
    }
    return out.concat(rows.slice(i));
}

// Efforts offered for a model: its own list, else the CLI's.
export function effortsFor(model, runtime) {
    return model?.efforts?.length ? model.efforts : (runtime?.efforts || []);
}

// `2026-11-17 16:09` in the viewer's own time zone.
export function localTime(iso) {
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return String(iso);
    const p = (n) => String(n).padStart(2, '0');
    return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
}

export function catalogLine(runtime) {
    const c = runtime.catalog || {};
    const parts = [runtime.version ? `${runtime.label} ${runtime.version}` : runtime.label,
        runtime.found === false ? 'chưa cài' : runtime.auth === 'authenticated' ? 'đã đăng nhập' : runtime.auth ? `đăng nhập: ${runtime.auth}` : null,
        c.source ? `nguồn ${c.source}` : null, c.scanned_at ? `quét ${localTime(c.scanned_at)}` : null,
        `${(runtime.models || []).length} model`];
    return parts.filter(Boolean).join(' · ');
}

function el(doc, tag, text, className) {
    const node = doc.createElement(tag);
    if (text !== undefined && text !== null) node.textContent = String(text);
    if (className) node.className = className;
    return node;
}

function button(doc, text, onClick, className = 'os-model-btn') {
    const b = el(doc, 'button', text, className);
    b.type = 'button';
    b.addEventListener('click', onClick);
    return b;
}

// The Models view: pick a role, then one of its CLI's scanned models and an effort.
export function mountModelsPanel({ doc, container, api, getState, roleId = null, onChanged = () => {} }) {
    let disposed = false;
    let catalog = null;
    let selected = roleId;
    let message = null;
    const wrap = el(doc, 'div', null, 'os-view-pad os-models');
    container.replaceChildren(wrap);

    async function load(refresh = false) {
        message = refresh ? 'Đang quét lại…' : 'Đang tải danh mục model…';
        render();
        try {
            catalog = await api.catalog(refresh);
            message = null;
        } catch (err) {
            message = `Không tải được danh mục: ${err.message}`;
        }
        if (!disposed) render();
    }

    function render() {
        if (disposed) return;
        const state = getState() || {};
        const roles = state.roles || [];
        if (!selected || !roles.some((r) => r.id === selected)) selected = roles[0]?.id || null;
        wrap.replaceChildren(el(doc, 'div', 'MODELS', 'os-eyebrow'));
        const picker = el(doc, 'div', null, 'os-models-roles');
        for (const role of roles) {
            const b = button(doc, role.id, () => { selected = role.id; render(); }, `os-model-role${role.id === selected ? ' on' : ''}`);
            b.setAttribute('aria-pressed', String(role.id === selected));
            picker.append(b);
        }
        wrap.append(picker);
        if (message) wrap.append(el(doc, 'p', message, 'os-panel-notice'));
        const role = roles.find((r) => r.id === selected);
        if (role) {
            wrap.append(el(doc, 'h3', `${role.id} · ${chipText(role)}`));
            const shown = roleChange(state.binding_changes, role.id);
            if (shown) {
                const line = el(doc, 'div', null, `os-model-change ${shown.kind}`);
                line.append(el(doc, 'small', shown.text));
                if (shown.kind === 'pending') {
                    line.append(button(doc, 'Huỷ', () => api.cancelChange(shown.change.change_id)
                        .then(onChanged).catch((err) => { message = err.message; render(); })));
                }
                wrap.append(line);
            }
            const runtime = catalog?.runtimes?.find((r) => r.id === role.runtime);
            if (catalog && !runtime) wrap.append(el(doc, 'p', `Không có danh mục cho ${role.cli || role.runtime}.`, 'os-panel-notice'));
            if (runtime) wrap.append(modelList(role, runtime));
        }
        if (catalog) wrap.append(runtimesPanel(catalog.runtimes || []));
    }

    function modelList(role, runtime) {
        const list = el(doc, 'div', null, 'os-model-list');
        if (runtime.catalog?.stale) list.append(el(doc, 'small', `⚠ dùng bản quét cũ: ${runtime.catalog.error || 'quét lại không được'}`, 'os-model-warn'));
        if (!runtime.models.length) list.append(el(doc, 'p', 'CLI này chưa liệt kê model nào.', 'os-panel-notice'));
        for (const model of runtime.models) {
            const row = el(doc, 'div', null, `os-model-row${model.id === role.model ? ' current' : ''}`);
            const name = el(doc, 'div', null, 'os-model-name');
            name.append(el(doc, 'b', model.label || model.id));
            const meta = [model.id !== model.label ? model.id : null, model.resolvedModel && model.resolvedModel !== model.id ? `→ ${model.resolvedModel}` : null]
                .filter(Boolean).join(' ');
            if (meta) name.append(el(doc, 'small', meta));
            if (model.hidden) name.append(el(doc, 'span', 'ẩn', 'os-model-badge'));
            if (model.isDefault) name.append(el(doc, 'span', 'mặc định', 'os-model-badge'));
            if (model.description) name.title = model.description;
            const efforts = effortsFor(model, runtime);
            const effort = el(doc, 'select');
            effort.setAttribute('aria-label', `${model.id} effort`);
            if (!efforts.length) { const o = el(doc, 'option', '—'); o.value = ''; effort.append(o); effort.disabled = true; }
            const wanted = model.id === role.model && role.effort ? role.effort : (model.defaultEffort || efforts[0] || '');
            for (const e of efforts) { const o = el(doc, 'option', e); o.value = e; o.selected = e === wanted; effort.append(o); }
            const apply = button(doc, 'Đổi', () => {
                apply.disabled = true;
                api.requestChange({ role: role.id, model: model.id, ...(effort.value ? { effort: effort.value } : {}) })
                    .then(() => { message = `Đã gửi: ${role.id} → ${model.id}. ${safePointText(role.id)}.`; onChanged(); })
                    .catch((err) => { message = err.message; apply.disabled = false; render(); });
            });
            row.append(name, effort, apply);
            list.append(row);
        }
        return list;
    }

    function runtimesPanel(runtimes) {
        const box = el(doc, 'div', null, 'os-runtimes');
        const head = el(doc, 'div', null, 'os-runtimes-head');
        head.append(el(doc, 'div', 'RUNTIMES & MODELS', 'os-eyebrow'), button(doc, 'Quét lại', () => load(true)));
        box.append(head);
        for (const runtime of runtimes) {
            const row = el(doc, 'div', null, 'os-runtime-row');
            row.append(el(doc, 'small', catalogLine(runtime)));
            if (runtime.catalog?.error) row.append(el(doc, 'small', `⚠ ${runtime.catalog.error}`, 'os-model-warn'));
            box.append(row);
        }
        return box;
    }

    load(false);
    return {
        update() { render(); },
        select(id) { selected = id; render(); },
        dispose() { disposed = true; container.replaceChildren(); },
    };
}
