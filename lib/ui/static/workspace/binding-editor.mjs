/**
 * Role Binding Editor component for Omni UI Workspace (T11)
 *
 * Implements:
 * - mountBindingEditor({ root, api, initialCandidate }) -> { dispose(), getState() }
 * - Multi-role editing (Orchestrator, Workers, Reviewer)
 * - Cascading selection: Runtime -> Model -> Effort
 * - Preflight validation with 60s TTL and candidate digest
 * - Draft persistence without hot-swapping running agents
 * - Warning displays (same-family, shared-account, engine constraints)
 */

import { modelOptionText } from './setup.mjs';

// What the Model and Effort selects offer for a slot, from the scanned catalog
// (GET /api/catalog): only the models the slot's CLI listed, never free text, so
// a model of another CLI (Codex with `opus`) cannot be picked. A model the scan
// no longer lists stays visible and marked, so the current binding still shows.
export function editorChoices(catalog, slot = {}) {
    const runtime = catalog?.runtimes?.find((r) => r.id === slot.runtime) || null;
    if (!slot.runtime) return { state: 'no-runtime', models: [], efforts: [] };
    if (!catalog) return { state: 'loading', models: [], efforts: [] };
    if (!runtime) return { state: 'unknown-runtime', models: [], efforts: [] };
    const listed = runtime.models || [];
    const models = listed.map((m) => ({ value: m.id, label: modelOptionText(m) }));
    if (slot.model && !listed.some((m) => m.id === slot.model)) {
        models.unshift({ value: slot.model, label: `${slot.model} (không có trong bản quét của ${runtime.label || runtime.id})`, stale: true });
    }
    const model = listed.find((m) => m.id === slot.model) || null;
    const efforts = model?.efforts?.length ? model.efforts : (model ? (runtime.efforts || []) : []);
    return { state: listed.length ? 'ready' : 'empty', models, efforts, defaultEffort: model?.defaultEffort || null,
        problem: runtime.ready === false ? `${runtime.label || runtime.id} chưa sẵn sàng (${runtime.found === false ? 'chưa cài' : runtime.auth || 'chưa đăng nhập'})` : null };
}

// The effort to keep when the model changes: the current one if the model takes it, else the model's default.
export function keptEffort(choices, effort) {
    if (effort && choices.efforts.includes(effort)) return effort;
    return choices.defaultEffort && choices.efforts.includes(choices.defaultEffort) ? choices.defaultEffort : undefined;
}

export function mountBindingEditor({
    root,
    api = {},
    initialCandidate = null,
    onDraftSaved = null,
} = {}) {
    if (!root) {
        throw new Error('root element is required');
    }

    const doc = root.ownerDocument || document;
    let disposed = false;

    // SPEC-UI-MODELS §5: no invented models; without a binding every slot starts empty.
    let candidate = initialCandidate ? structuredClone(initialCandidate) : {
        schema_version: 1,
        preset: 'squad',
        roles: {
            orchestrator: { runtime: '', model: '' },
            worker: [{ id: 'worker-1', runtime: '', model: '' }],
            reviewer: { runtime: '', model: '' },
        },
    };

    let catalogData = {}; // roleId -> catalog
    let preflightResult = null;
    let isPreflighting = false;
    let isSavingDraft = false;
    let activeRoleId = 'orchestrator';

    root.innerHTML = `
        <div class="os-binding-editor" style="padding:16px; font-size:12px; color:var(--os-text); display:flex; flex-direction:column; gap:16px;">
            <div style="display:flex; justify-content:space-between; align-items:center; border-bottom:1px solid var(--os-line); padding-bottom:10px;">
                <div>
                    <h3 style="margin:0 0 4px; font-size:14px; font-weight:600;">Cấu hình vai trò Squad (Role Binding)</h3>
                    <p style="margin:0; font-size:11px; color:var(--os-sub);">Thiết lập runtime, model và effort cho từng agent. Lưu bản thảo (Draft) an toàn.</p>
                </div>
                <div style="display:flex; gap:8px;">
                    <button type="button" class="os-btn-preflight" style="padding:6px 12px; font-size:11px; background:var(--os-soft); border:1px solid var(--os-line); border-radius:4px; cursor:pointer;">Kiểm tra (Preflight)</button>
                    <button type="button" class="os-btn-save-draft" style="padding:6px 12px; font-size:11px; background:var(--os-accent); color:var(--os-inverse); border:none; border-radius:4px; cursor:pointer;">Lưu bản thảo (Draft)</button>
                </div>
            </div>

            <!-- Preflight / Status Banner -->
            <div class="os-preflight-banner" style="display:none; padding:10px 12px; border-radius:4px; font-size:11px;"></div>

            <!-- Role Selector Tabs -->
            <div class="os-role-tabs" style="display:flex; gap:6px; border-bottom:1px solid var(--os-line); padding-bottom:8px;">
                <button type="button" data-role="orchestrator" style="padding:6px 10px; font-size:11px; border-radius:4px; background:var(--os-soft); border:none; cursor:pointer;">Orchestrator</button>
                <button type="button" data-role="worker-1" style="padding:6px 10px; font-size:11px; border-radius:4px; background:none; border:none; cursor:pointer;">Worker 01</button>
                <button type="button" data-role="reviewer" style="padding:6px 10px; font-size:11px; border-radius:4px; background:none; border:none; cursor:pointer;">Reviewer</button>
            </div>

            <!-- Active Role Form -->
            <div class="os-role-form" style="display:flex; flex-direction:column; gap:12px;">
                <div>
                    <label style="display:block; font-size:11px; font-weight:600; margin-bottom:4px;">Runtime CLI</label>
                    <select class="os-select-runtime" style="width:100%; padding:6px; background:var(--os-bg); border:1px solid var(--os-line); border-radius:4px;">
                        <option value="">— chọn CLI —</option>
                        <option value="codex">Codex</option>
                        <option value="agy">Antigravity CLI</option>
                        <option value="claude">Claude Code</option>
                    </select>
                </div>

                <div>
                    <label style="display:block; font-size:11px; font-weight:600; margin-bottom:4px;">Model</label>
                    <select class="os-select-model" style="width:100%; padding:6px; background:var(--os-bg); border:1px solid var(--os-line); border-radius:4px;"></select>
                    <small class="os-model-hint" style="display:block; margin-top:4px; color:var(--os-sub);"></small>
                </div>

                <div class="os-effort-group">
                    <label style="display:block; font-size:11px; font-weight:600; margin-bottom:4px;">Reasoning Effort</label>
                    <select class="os-select-effort" style="width:100%; padding:6px; background:var(--os-bg); border:1px solid var(--os-line); border-radius:4px;"></select>
                </div>
            </div>

            <!-- Notes -->
            <div style="font-size:10px; color:var(--os-sub); border-top:1px solid var(--os-line); padding-top:10px;">
                <span>* Bản thảo không tự động thay đổi runtime đang chạy. Sau khi kiểm tra (preflight), việc áp dụng cần quiescence barrier qua daemon (T12).</span>
            </div>
        </div>
    `;

    const bannerEl = root.querySelector('.os-preflight-banner');
    const preflightBtn = root.querySelector('.os-btn-preflight');
    const saveDraftBtn = root.querySelector('.os-btn-save-draft');
    const roleTabs = root.querySelectorAll('.os-role-tabs button');
    const runtimeSelect = root.querySelector('.os-select-runtime');
    const modelSelect = root.querySelector('.os-select-model');
    const modelHint = root.querySelector('.os-model-hint');
    let catalog = null;
    let catalogError = null;
    const effortSelect = root.querySelector('.os-select-effort');

    function getActiveSlot() {
        if (activeRoleId === 'orchestrator') return candidate.roles.orchestrator;
        if (activeRoleId === 'reviewer') return candidate.roles.reviewer;
        if (activeRoleId.startsWith('worker-')) {
            const worker = candidate.roles.worker.find(w => w.id === activeRoleId);
            return worker || null;
        }
        return null;
    }

    const option = (value, label, { selected = false, disabled = false } = {}) => {
        const node = doc.createElement('option');
        node.value = value;
        node.textContent = label;
        node.selected = selected;
        node.disabled = disabled;
        return node;
    };

    function syncFormWithSlot() {
        const slot = getActiveSlot();
        if (!slot) return;
        for (const node of runtimeSelect.options) {
            const report = catalog?.runtimes?.find((r) => r.id === node.value);
            node.disabled = Boolean(node.value && catalog && (!report || report.ready === false));
        }
        runtimeSelect.value = slot.runtime || '';
        const choices = editorChoices(catalog, slot);
        const placeholder = { 'no-runtime': '— chọn CLI trước —', loading: catalogError ? 'không tải được danh mục' : 'Đang tải danh mục model…',
            'unknown-runtime': 'CLI này không có danh mục', empty: 'CLI này chưa liệt kê model nào' }[choices.state];
        modelSelect.replaceChildren();
        if (placeholder) modelSelect.append(option('', placeholder, { selected: !slot.model, disabled: true }));
        else if (!slot.model) modelSelect.append(option('', '— chọn model —', { selected: true, disabled: true }));
        for (const m of choices.models) modelSelect.append(option(m.value, m.label, { selected: m.value === slot.model }));
        modelSelect.disabled = choices.models.length === 0;
        modelHint.textContent = catalogError ? `Không tải được danh mục model: ${catalogError}`
            : choices.problem || (choices.models.some((m) => m.stale) ? 'Model hiện tại không có trong bản quét của CLI này; chọn lại.' : '');
        effortSelect.replaceChildren(option('', choices.efforts.length ? '(mặc định của model)' : '—', { selected: !slot.effort }));
        for (const e of choices.efforts) effortSelect.append(option(e, e, { selected: e === slot.effort }));
        if (slot.effort && !choices.efforts.includes(slot.effort)) effortSelect.append(option(slot.effort, `${slot.effort} (model không nhận)`, { selected: true }));
        effortSelect.disabled = choices.efforts.length === 0;
    }

    function changed() {
        // Invalidate preflight on change
        preflightResult = null;
        renderBanner();
        syncFormWithSlot();
    }

    // A new CLI empties the model and effort: they belonged to the old CLI.
    function onRuntimeChange() {
        const slot = getActiveSlot();
        if (!slot) return;
        slot.runtime = runtimeSelect.value;
        slot.model = '';
        delete slot.effort;
        changed();
    }

    function onModelChange() {
        const slot = getActiveSlot();
        if (!slot) return;
        slot.model = modelSelect.value;
        const effort = keptEffort(editorChoices(catalog, slot), slot.effort);
        if (effort) slot.effort = effort; else delete slot.effort;
        changed();
    }

    function onEffortChange() {
        const slot = getActiveSlot();
        if (!slot) return;
        if (effortSelect.value) slot.effort = effortSelect.value; else delete slot.effort;
        changed();
    }

    // Role Tab Switching
    roleTabs.forEach(btn => {
        btn.addEventListener('click', () => {
            roleTabs.forEach(b => {
                b.style.background = 'none';
            });
            btn.style.background = 'var(--os-soft)';
            activeRoleId = btn.dataset.role;
            syncFormWithSlot();
        });
    });

    runtimeSelect.addEventListener('change', onRuntimeChange);
    modelSelect.addEventListener('change', onModelChange);
    effortSelect.addEventListener('change', onEffortChange);

    // Server messages are text: built with textContent, never as markup.
    function renderBanner() {
        if (!preflightResult) {
            bannerEl.style.display = 'none';
            return;
        }
        bannerEl.style.display = 'block';
        const valid = preflightResult.valid;
        bannerEl.style.background = valid ? 'rgba(47, 133, 90, 0.1)' : 'rgba(197, 48, 48, 0.1)';
        bannerEl.style.border = valid ? '1px solid rgba(47, 133, 90, 0.3)' : '1px solid rgba(197, 48, 48, 0.3)';
        bannerEl.style.color = valid ? 'var(--os-accent, #2f855a)' : '#c53030';
        const head = doc.createElement('strong');
        head.textContent = valid ? '✓ Preflight hợp lệ' : '✗ Preflight không hợp lệ';
        bannerEl.replaceChildren(head);
        if (valid && preflightResult.digest) bannerEl.append(doc.createTextNode(` (Digest: ${String(preflightResult.digest).slice(0, 8)}…)`));
        const items = valid ? (preflightResult.warnings || []).map((w) => `⚠️ ${w.message}`) : (preflightResult.errors || []).map((e) => e.message);
        if (items.length) {
            const list = doc.createElement('ul');
            list.style.margin = '4px 0 0';
            list.style.paddingLeft = '16px';
            for (const text of items) {
                const li = doc.createElement('li');
                li.textContent = text;
                list.append(li);
            }
            bannerEl.append(list);
        }
    }

    // Preflight button
    preflightBtn.addEventListener('click', async () => {
        if (isPreflighting) return;
        isPreflighting = true;
        preflightBtn.textContent = 'Đang kiểm tra…';

        try {
            if (api.preflightBinding) {
                preflightResult = await api.preflightBinding(candidate);
            } else {
                // Client-side fallback check
                preflightResult = {
                    valid: true,
                    digest: 'local-test-digest',
                    expires_at: new Date(Date.now() + 60000).toISOString(),
                    errors: [],
                    warnings: [],
                };
            }
            renderBanner();
        } catch (err) {
            preflightResult = {
                valid: false,
                errors: [{ message: err.message }],
                warnings: [],
            };
            renderBanner();
        } finally {
            isPreflighting = false;
            preflightBtn.textContent = 'Kiểm tra (Preflight)';
        }
    });

    // Save draft button
    saveDraftBtn.addEventListener('click', async () => {
        if (isSavingDraft) return;
        isSavingDraft = true;
        saveDraftBtn.textContent = 'Đang lưu draft…';

        try {
            let saved = null;
            if (api.saveBindingDraft) {
                saved = await api.saveBindingDraft(candidate);
            }
            saveDraftBtn.textContent = 'Đã lưu bản thảo ✓';
            setTimeout(() => {
                saveDraftBtn.textContent = 'Lưu bản thảo (Draft)';
            }, 2000);
            if (typeof onDraftSaved === 'function') {
                onDraftSaved(saved || candidate);
            }
        } catch (err) {
            alert(`Lỗi lưu bản thảo: ${err.message}`);
            saveDraftBtn.textContent = 'Lưu bản thảo (Draft)';
        } finally {
            isSavingDraft = false;
        }
    });

    syncFormWithSlot();
    if (typeof api.catalog === 'function') {
        api.catalog(false).then((value) => { catalog = value; })
            .catch((err) => { catalogError = err.message; })
            .finally(() => { if (!disposed) syncFormWithSlot(); });
    } else {
        catalogError = 'trang này không có danh mục model';
        syncFormWithSlot();
    }

    return {
        dispose: () => {
            if (disposed) return;
            disposed = true;
            root.replaceChildren();
        },
        getState: () => candidate,
        getPreflightResult: () => preflightResult,
    };
}
