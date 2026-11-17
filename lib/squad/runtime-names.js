'use strict';

// SPEC-UI-MODELS §2 (M1): one way to name who runs what, wherever a person looks.
// A role reads `role · CLI · model (effort)`, with an alias resolution when one is
// known. The discussion wire roles `astra`/`argon` and the worker slot name `agy`
// never reach this text: `astra` was read as Codex's model `gpt-6-astra` while it
// ran `gpt-6.1-sol`, and a Claude worker showed as `agy`.

const CLI_LABELS = Object.freeze({ codex: 'Codex', claude: 'Claude Code', agy: 'Antigravity CLI' });
const SIDE_LABELS = Object.freeze({ astra: 'orchestrator-side', argon: 'worker-side' });

function cliLabel(runtime) {
    return CLI_LABELS[runtime] || (typeof runtime === 'string' && runtime ? runtime : 'unknown CLI');
}

function sideLabel(role) {
    return SIDE_LABELS[role] || role;
}

// `sonnet → claude-sonnet-5-5` only when the resolution adds information.
function modelLabel(model, resolvedModel) {
    if (!model) return 'unknown model';
    return resolvedModel && resolvedModel !== model ? `${model} → ${resolvedModel}` : model;
}

function roleLine({ role, runtime, model, effort, resolvedModel } = {}) {
    const parts = [role, cliLabel(runtime), `${modelLabel(model, resolvedModel)}${effort ? ` (${effort})` : ''}`];
    return parts.filter(Boolean).join(' · ');
}

// A discussion binding names its CLI in `runtime`; bindings written before M1 only
// carry the slot in `provider`, where the worker slot `agy` may hide another CLI.
function bindingLine(binding) {
    if (!binding) return null;
    return roleLine({ role: sideLabel(binding.role), runtime: binding.runtime || binding.provider,
        model: binding.model, effort: binding.effort });
}

module.exports = { CLI_LABELS, cliLabel, sideLabel, modelLabel, roleLine, bindingLine };
