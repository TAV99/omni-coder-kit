'use strict';

const { NESTED_ENV } = require('./hook-nesting');

const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { exactExternalOperation } = require('./external-operations');
const { OMNI_DUAL_TOOLS } = require('./mcp-tools');
const { ensureFreshDaemon } = require('./daemon-freshness');

const {
    createDaemonClient,
    DualDaemonClientError,
} = require('./daemon-client');

class DualHookBridgeError extends Error {
    constructor(code, message, details = {}) {
        super(message);
        this.name = 'DualHookBridgeError';
        this.code = code;
        this.details = details;
    }
}

const ALLOWED_EVENT_NAMES = new Set([
    'SessionStart',
    'UserPromptSubmit',
    'PreToolUse',
    'PostToolUse',
    'Stop',
]);

function quoteWindowsCommandLineArg(value) {
    const text = String(value);
    if (text.length === 0) return '""';
    if (!/[\s"]/u.test(text)) return text;

    let quoted = '"';
    let backslashes = 0;
    for (const char of text) {
        if (char === '\\') {
            backslashes++;
            continue;
        }
        if (char === '"') {
            quoted += '\\'.repeat(backslashes * 2 + 1) + '"';
            backslashes = 0;
            continue;
        }
        quoted += '\\'.repeat(backslashes) + char;
        backslashes = 0;
    }
    quoted += '\\'.repeat(backslashes * 2) + '"';
    return quoted;
}

function quotePowerShellLiteral(value) {
    return `'${String(value).replace(/'/g, "''")}'`;
}

function spawnDaemonProcess({
    workspaceRoot,
    daemonEntrypoint,
    spawnImpl = spawn,
    platform = process.platform,
}) {
    if (platform === 'win32') {
        const argumentLine = [daemonEntrypoint, '--workspace', workspaceRoot]
            .map(quoteWindowsCommandLineArg)
            .join(' ');
        const startProcess = [
            `Start-Process -FilePath ${quotePowerShellLiteral(process.execPath)}`,
            `-ArgumentList ${quotePowerShellLiteral(argumentLine)}`,
            `-WorkingDirectory ${quotePowerShellLiteral(workspaceRoot)}`,
            '-WindowStyle Hidden',
        ].join(' ');
        const script = `$ErrorActionPreference = 'Stop'; ${startProcess}`;
        const encoded = Buffer.from(script, 'utf16le').toString('base64');
        return spawnImpl('powershell.exe', [
            '-NoLogo',
            '-NoProfile',
            '-NonInteractive',
            '-EncodedCommand',
            encoded,
        ], {
            cwd: workspaceRoot,
            shell: false,
            windowsHide: true,
            stdio: 'ignore',
        });
    }

    const log = require('./daemon-diagnostics').openDaemonLogStdio(require('./daemon-lock').getRuntimeDir(workspaceRoot));
    let child;
    try {
        child = spawnImpl(process.execPath, [daemonEntrypoint, '--workspace', workspaceRoot], {
            cwd: workspaceRoot,
            shell: false,
            windowsHide: true,
            detached: true,
            stdio: log.stdio,
        });
    } finally { log.close(); }
    if (child && typeof child.unref === 'function') {
        child.unref();
    }
    return child;
}

const KNOWN_MCP_PATH_KEYS = new Set([
    'path',
    'paths',
    'file',
    'files',
    'file_path',
    'file_paths',
    'filepath',
    'filepaths',
    'filename',
    'filenames',
    'dest',
    'dests',
    'destination',
    'destinations',
    'target',
    'targets',
    'targetpath',
    'targetpaths',
    'target_path',
    'target_paths',
    'targetfile',
    'targetfiles',
    'target_file',
    'target_files',
    'to',
    'src',
    'srcs',
    'source',
    'sources',
    'outputpath',
    'outputpaths',
    'output_path',
    'output_paths',
    'target_dir',
    'target_dirs',
    'dir',
    'dirs',
    'directory',
    'directories',
]);

const MCP_READ_ONLY_TOOLS = new Set([
    'mcp__fs__read_file',
    'mcp__fs__read_multiple_files',
    'mcp__fs__list_directory',
    'mcp__fs__directory_tree',
    'mcp__fs__search_files',
    'mcp__fs__get_file_info',
    'mcp__browser__screenshot',
    'mcp__browser__snapshot',
]);

const MCP_BROWSER_CAPTURE_TOOLS = new Set([
    'mcp__browser__screenshot',
    'mcp__browser__snapshot',
]);

const MCP_LOCAL_MUTATION_TOOLS = new Set([
    'mcp__fs__write_file',
    'mcp__fs__edit_file',
    'mcp__fs__create_directory',
    'mcp__fs__move_file',
]);

const NODE_INSPECTION_FLAGS = new Set(['-c', '--check', '-v', '--version']);

const READ_ONLY_PIPE_FILTERS = new Set([
    'head',
    'tail',
    'wc',
    'sort',
    'uniq',
    'cat',
    'select-object',
    'where-object',
    'measure-object',
    'out-string',
    'findstr',
]);

const MAX_RECURSION_DEPTH = 5;
const MAX_VISITED_NODES = 200;
const MAX_EXTRACTED_PATHS = 50;
const MAX_STRING_FIELD_LEN = 1024;
// additionalContext also carries the user's inbox messages (SPEC-SQUAD-P6 §4.2).
const MAX_CONTEXT_FIELD_LEN = 8 * 1024;
const MAX_STDOUT_BYTES = 16 * 1024; // 16 KiB

function validateHookInput(input) {
    if (!input || typeof input !== 'object' || Array.isArray(input)) {
        throw new DualHookBridgeError('DUAL_HOOK_INPUT_INVALID', 'Input must be a non-null object');
    }

    if (typeof input.session_id !== 'string' || input.session_id.trim().length === 0) {
        throw new DualHookBridgeError('DUAL_HOOK_INPUT_INVALID', 'session_id is required and must be a non-empty string');
    }

    if (typeof input.cwd !== 'string' || input.cwd.trim().length === 0) {
        throw new DualHookBridgeError('DUAL_HOOK_INPUT_INVALID', 'cwd is required and must be a non-empty string');
    }

    if (typeof input.hook_event_name !== 'string' || input.hook_event_name.trim().length === 0) {
        throw new DualHookBridgeError('DUAL_HOOK_INPUT_INVALID', 'hook_event_name is required and must be a non-empty string');
    }

    const eventName = input.hook_event_name.trim();

    if (!ALLOWED_EVENT_NAMES.has(eventName)) {
        throw new DualHookBridgeError(
            'DUAL_HOOK_INPUT_INVALID',
            'Unsupported hook_event_name'
        );
    }

    if (eventName === 'PreToolUse') {
        if (typeof input.tool_name !== 'string' || input.tool_name.trim().length === 0) {
            throw new DualHookBridgeError('DUAL_HOOK_INPUT_INVALID', 'tool_name is required for PreToolUse');
        }
        if (!input.tool_input || typeof input.tool_input !== 'object' || Array.isArray(input.tool_input)) {
            throw new DualHookBridgeError('DUAL_HOOK_INPUT_INVALID', 'tool_input is required for PreToolUse');
        }
    } else if (eventName === 'PostToolUse') {
        if (typeof input.tool_name !== 'string' || input.tool_name.trim().length === 0) {
            throw new DualHookBridgeError('DUAL_HOOK_INPUT_INVALID', 'tool_name is required for PostToolUse');
        }
        if (!input.tool_input || typeof input.tool_input !== 'object' || Array.isArray(input.tool_input)) {
            throw new DualHookBridgeError('DUAL_HOOK_INPUT_INVALID', 'tool_input is required for PostToolUse');
        }
        if (input.tool_response === undefined) {
            throw new DualHookBridgeError('DUAL_HOOK_INPUT_INVALID', 'tool_response is required for PostToolUse');
        }
    }

    return {
        session_id: input.session_id,
        cwd: input.cwd,
        hook_event_name: eventName,
        turn_id: typeof input.turn_id === 'string' ? input.turn_id : undefined,
        tool_name: typeof input.tool_name === 'string' ? input.tool_name : undefined,
        tool_use_id: typeof input.tool_use_id === 'string' ? input.tool_use_id : undefined,
        tool_input: input.tool_input,
        tool_response: input.tool_response,
        stop_hook_active: Boolean(input.stop_hook_active),
        session_mode: typeof input.session_mode === 'string' ? input.session_mode : undefined,
        source: typeof input.source === 'string' ? input.source : undefined,
    };
}

function cleanAndValidateRepoPath(candidate, { workspaceRoot } = {}) {
    if (typeof candidate !== 'string' || candidate.length === 0 || candidate.includes('\0')) {
        throw new DualHookBridgeError('DUAL_PATH_INVALID', 'Path must be a non-empty string without NUL bytes');
    }

    let cleaned = candidate.trim();
    if ((cleaned.startsWith('"') && cleaned.endsWith('"')) || (cleaned.startsWith("'") && cleaned.endsWith("'"))) {
        cleaned = cleaned.slice(1, -1).trim();
    }

    const isWindowsAbsolute = path.win32.isAbsolute(cleaned) || /^[a-zA-Z]:/.test(cleaned) || cleaned.startsWith('\\');
    const isPosixAbsolute = path.posix.isAbsolute(cleaned);
    if (isWindowsAbsolute || isPosixAbsolute) {
        if (typeof workspaceRoot !== 'string' || workspaceRoot.length === 0) {
            throw new DualHookBridgeError('DUAL_PATH_INVALID', 'Absolute repository path requires a workspace root');
        }
        const rootIsWindows = path.win32.isAbsolute(workspaceRoot) || /^[a-zA-Z]:/.test(workspaceRoot) || workspaceRoot.startsWith('\\');
        if (rootIsWindows !== isWindowsAbsolute) {
            throw new DualHookBridgeError('DUAL_PATH_INVALID', 'Absolute repository path uses a different platform root');
        }
        const pathApi = isWindowsAbsolute ? path.win32 : path.posix;
        const canonicalRoot = pathApi.resolve(workspaceRoot);
        const canonicalTarget = pathApi.resolve(cleaned);
        const relative = pathApi.relative(canonicalRoot, canonicalTarget);
        if (
            relative.length === 0 ||
            relative === '..' ||
            relative.startsWith(`..${pathApi.sep}`) ||
            pathApi.isAbsolute(relative)
        ) {
            throw new DualHookBridgeError('DUAL_PATH_INVALID', 'Absolute repository path is outside the workspace');
        }
        cleaned = relative;
    }

    const slashPath = cleaned.replace(/\\/g, '/');
    const segments = slashPath.split('/');
    if (segments.some((seg) => seg === '..')) {
        throw new DualHookBridgeError('DUAL_PATH_INVALID', `Path traversal is forbidden`);
    }

    const normalized = path.posix.normalize(slashPath).replace(/^\.\//, '');
    if (!normalized || normalized === '.' || normalized.startsWith('../')) {
        throw new DualHookBridgeError('DUAL_PATH_INVALID', `Invalid repository path`);
    }

    return normalized;
}

const EXACT_FRAMING_LINES = new Set([
    '*** Begin Patch',
    '*** End Patch',
    '*** End of File',
]);

function extractPatchPaths(commandOrText, options = {}) {
    if (typeof commandOrText !== 'string' || commandOrText.trim().length === 0) {
        return [];
    }

    const lines = commandOrText.split(/\r?\n/);
    const paths = new Set();

    const patchHeaderPattern = /^\*\*\*\s+(Add File|Update File|Delete File|Move to):(.*)$/;

    for (const rawLine of lines) {
        const line = rawLine.trim();
        if (line.startsWith('***')) {
            if (EXACT_FRAMING_LINES.has(line)) {
                continue;
            }

            const match = patchHeaderPattern.exec(line);
            if (match) {
                const rawPath = match[2].trim();
                if (rawPath.length === 0) {
                    throw new DualHookBridgeError('DUAL_PATCH_INVALID', 'Patch header has empty path');
                }
                const validPath = cleanAndValidateRepoPath(rawPath, options);
                paths.add(validPath);
            } else {
                throw new DualHookBridgeError(
                    'DUAL_PATCH_INVALID',
                    'Malformed or unsupported patch header'
                );
            }
        }
    }

    return Array.from(paths).sort();
}

function extractMcpPaths(toolInput, options = {}) {
    if (!toolInput || typeof toolInput !== 'object') {
        return [];
    }

    const state = {
        visited: 0,
        collected: new Set(),
    };

    function traverse(node, depth, isUnderKnownKey) {
        if (!node || typeof node !== 'object') {
            if (isUnderKnownKey && typeof node === 'string') {
                const valid = cleanAndValidateRepoPath(node, options);
                state.collected.add(valid);
                if (state.collected.size > MAX_EXTRACTED_PATHS) {
                    throw new DualHookBridgeError(
                        'DUAL_MCP_BOUNDS_EXCEEDED',
                        `MCP path extraction exceeded maximum path count (${MAX_EXTRACTED_PATHS})`
                    );
                }
            }
            return;
        }

        state.visited++;
        if (state.visited > MAX_VISITED_NODES || depth > MAX_RECURSION_DEPTH) {
            throw new DualHookBridgeError(
                'DUAL_MCP_BOUNDS_EXCEEDED',
                'MCP path extraction exceeded recursion depth or node limit'
            );
        }

        if (Array.isArray(node)) {
            for (const elem of node) {
                if (typeof elem === 'string') {
                    if (isUnderKnownKey) {
                        const valid = cleanAndValidateRepoPath(elem);
                        state.collected.add(valid);
                        if (state.collected.size > MAX_EXTRACTED_PATHS) {
                            throw new DualHookBridgeError(
                                'DUAL_MCP_BOUNDS_EXCEEDED',
                                `MCP path extraction exceeded maximum path count (${MAX_EXTRACTED_PATHS})`
                            );
                        }
                    }
                    // String under unknown key array is ignored (never collected)
                } else if (typeof elem === 'object' && elem !== null) {
                    traverse(elem, depth + 1, isUnderKnownKey);
                }
            }
        } else {
            for (const [key, value] of Object.entries(node)) {
                const lowerKey = key.toLowerCase();
                const isKnown = KNOWN_MCP_PATH_KEYS.has(lowerKey);
                traverse(value, depth + 1, isKnown);
            }
        }
    }

    traverse(toolInput, 0, false);
    return Array.from(state.collected).sort();
}

const EVENT_HINT_PATTERN = /["']hook_event_name["']\s*:\s*["'](SessionStart|UserPromptSubmit|PreToolUse|PostToolUse|Stop)["']/;

function extractEventHint(chunkOrPrefix) {
    if (typeof chunkOrPrefix !== 'string' && !Buffer.isBuffer(chunkOrPrefix)) {
        return null;
    }
    const prefixStr = typeof chunkOrPrefix === 'string'
        ? chunkOrPrefix.slice(0, 4096)
        : chunkOrPrefix.toString('utf8', 0, Math.min(chunkOrPrefix.length, 4096));

    const match = EVENT_HINT_PATTERN.exec(prefixStr);
    return match ? match[1] : null;
}

function safeTokenizeBash(commandStr) {
    if (typeof commandStr !== 'string') return [];
    const tokens = [];
    let current = '';
    let inSingleQuote = false;
    let inDoubleQuote = false;

    for (let i = 0; i < commandStr.length; i++) {
        const char = commandStr[i];
        if (char === "'" && !inDoubleQuote) {
            inSingleQuote = !inSingleQuote;
        } else if (char === '"' && !inSingleQuote) {
            inDoubleQuote = !inDoubleQuote;
        } else if (/\s/.test(char) && !inSingleQuote && !inDoubleQuote) {
            if (current.length > 0) {
                tokens.push(current);
                current = '';
            }
        } else {
            current += char;
        }
    }
    if (current.length > 0) {
        tokens.push(current);
    }
    return tokens;
}

function stripSafeStderrRedirects(cmd) {
    if (typeof cmd !== 'string') return '';
    return cmd.replace(/2>\s*(?:&1|\/dev\/null|nul|\$null)\b/gi, ' ');
}

function splitCompoundShellCommand(rawCmd) {
    if (typeof rawCmd !== 'string') return null;
    const cmd = stripSafeStderrRedirects(rawCmd).trim();
    if (!cmd) return null;

    const segments = [];
    let current = '';
    let inSingleQuote = false;
    let inDoubleQuote = false;

    for (let i = 0; i < cmd.length; i++) {
        const char = cmd[i];
        const nextChar = i + 1 < cmd.length ? cmd[i + 1] : '';

        if (char === "'" && !inDoubleQuote) {
            inSingleQuote = !inSingleQuote;
            current += char;
            continue;
        }

        if (char === '"' && !inSingleQuote) {
            inDoubleQuote = !inDoubleQuote;
            current += char;
            continue;
        }

        if (inSingleQuote) {
            current += char;
            continue;
        }

        if (char === '`') return null;
        if (char === '$' && nextChar === '(') return null;
        if (char === '<' && nextChar === '(') return null;
        if (char === '\n' || char === '\r') return null;

        if (inDoubleQuote) {
            current += char;
            continue;
        }

        if (char === '>' || char === '<') return null;

        if (char === '&') {
            if (nextChar === '&') {
                const seg = current.trim();
                if (!seg) return null;
                segments.push(seg);
                current = '';
                i++;
                continue;
            }
            return null;
        }

        if (char === '|') {
            if (nextChar === '|') {
                const seg = current.trim();
                if (!seg) return null;
                segments.push(seg);
                current = '';
                i++;
                continue;
            }
            const seg = current.trim();
            if (!seg) return null;
            segments.push(seg);
            current = '';
            continue;
        }

        if (char === ';') {
            const seg = current.trim();
            if (!seg) return null;
            segments.push(seg);
            current = '';
            continue;
        }

        current += char;
    }

    if (inSingleQuote || inDoubleQuote) return null;

    const lastSeg = current.trim();
    if (!lastSeg && segments.length > 0) return null;
    if (lastSeg) segments.push(lastSeg);

    return segments.length > 0 ? segments : null;
}

function validateSetupFlags(flags) {
    const allowedFlags = new Set(['--dry-run', '--force', '--json']);
    const seen = new Set();

    for (const flag of flags) {
        if (!allowedFlags.has(flag)) {
            return false;
        }
        if (seen.has(flag)) {
            return false; // Reject duplicates
        }
        seen.add(flag);
    }
    return true;
}

function validatePackageAuditArgs(tokens) {
    if (!Array.isArray(tokens) || tokens.length < 2 || tokens[1].toLowerCase() !== 'audit') {
        return false;
    }

    const allowedFlags = new Set(['--json']);
    const auditLevel = /^--audit-level=(low|moderate|high|critical|none)$/u;
    const seen = new Set();
    for (const token of tokens.slice(2)) {
        const lower = token.toLowerCase();
        if ((!allowedFlags.has(lower) && !auditLevel.test(lower)) || seen.has(lower)) {
            return false;
        }
        seen.add(lower);
    }
    return true;
}

function validateDualInspectionArgs(args) {
    if (!Array.isArray(args)) return false;
    if (args.length === 2 && args[0] === 'dual' && (args[1] === '--help' || args[1] === '-h')) return true;

    const taskId = /^(TASK-\d+|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/iu;
    const statusTaskId = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/u;
    if (args.length === 3 && args[0] === 'dual' && args[1] === 'status') {
        return args[2] === '--help' || statusTaskId.test(args[2]);
    }
    if (args.length === 2 && args[0] === 'dual' && args[1] === 'qc') return true;
    if (args.length === 3 && args[0] === 'dual' && args[1] === 'qc') {
        return taskId.test(args[2]) || args[2] === '--json';
    }
    if (args.length === 4 && args[0] === 'dual' && args[1] === 'qc') {
        return taskId.test(args[2]) && args[3] === '--json';
    }
    if (args.length >= 3 && args[0] === 'dual' && (args[1] === 'phase' || args[1] === 'run' || args[1] === 'resume')) {
        const validPhases = new Set(['scout', 'spec', 'implement', 'review', 'scope']);
        if (args[1] === 'phase') {
            return validPhases.has(args[2]) && (args.length === 3 || (args.length === 4 && taskId.test(args[3])));
        }
        return true;
    }
    if (args.length >= 2 && args[0] === 'dual' && args[1] === 'daemon') {
        const sub = args[2];
        return ['status', 'stop', 'start'].includes(sub);
    }
    return false;
}

function validateDualRecoveryArgs(args) {
    if (!Array.isArray(args) || args[0] !== 'dual' || args[1] !== 'daemon' || args[2] !== 'recover') return false;
    const flags = args.slice(3);
    if (!flags.includes('--if-pristine')) return false;
    const allowed = new Set(['--if-pristine', '--json']);
    return flags.length >= 1 && flags.length <= 2 && flags.every((flag) => allowed.has(flag)) && new Set(flags).size === flags.length;
}

function validateDualBootstrapArgs(args) {
    if (!Array.isArray(args) || args[0] !== 'dual' || args[1] !== 'bootstrap') return false;
    const flags = args.slice(2);
    return flags.length === 0 || (flags.length === 1 && (flags[0] === '--json' || flags[0] === '--help'));
}

function validateSkillsArgs(args) {
    if (!Array.isArray(args)) return false;
    if (args.length === 0) return true;
    if (args.length === 1) return args[0] === '-y' || args[0] === '--yes' || args[0] === '--help' || args[0] === '-h' || args[0] === 'list';
    if (args[0] === 'find' || args[0] === 'search') return true;
    if (args[0] !== 'add' && args[0] !== 'install') return false;

    const rest = args.slice(1);
    let source = null;
    let name = null;
    let target = null;
    for (let i = 0; i < rest.length; i++) {
        const arg = rest[i];
        if (typeof arg !== 'string') return false;
        if (arg === '-y' || arg === '--yes' || arg === '--force' || arg === '-h' || arg === '--help') {
            continue;
        }
        if (arg === '--name') {
            if (i + 1 >= rest.length || typeof rest[i + 1] !== 'string') return false;
            name = rest[++i];
            if (!/^[a-zA-Z0-9._-]+$/u.test(name)) return false;
            continue;
        }
        if (arg.startsWith('--name=')) {
            name = arg.slice('--name='.length);
            if (!/^[a-zA-Z0-9._-]+$/u.test(name)) return false;
            continue;
        }
        if (arg === '--target') {
            if (i + 1 >= rest.length || typeof rest[i + 1] !== 'string') return false;
            target = rest[++i];
            if (!/^[a-zA-Z0-9._/-]+$/u.test(target)) return false;
            continue;
        }
        if (arg.startsWith('--target=')) {
            target = arg.slice('--target='.length);
            if (!/^[a-zA-Z0-9._/-]+$/u.test(target)) return false;
            continue;
        }
        if (arg.startsWith('-')) return false;
        if (source !== null) return false;
        source = arg;
    }

    if (!source || typeof source !== 'string' || source.length === 0 || source.length > 512 || /[\u0000-\u0020\u007f\\]/u.test(source)) {
        return false;
    }

    // Allow standard skill names, owner/repo, gh:owner/repo, and https URLs
    if (/^[a-zA-Z0-9._-]+(?:\/[a-zA-Z0-9._/-]+)?$/u.test(source)) {
        return !source.split('/').some((segment) => segment === '.' || segment === '..');
    }

    if (/^gh:[a-zA-Z0-9_-]+\/[a-zA-Z0-9._-]+(?:\/[a-zA-Z0-9._/-]+)?$/u.test(source)) {
        return !source.slice(3).split('/').some((segment) => segment === '.' || segment === '..');
    }

    try {
        const url = new URL(source);
        return (
            url.protocol === 'https:' &&
            url.hostname.length > 0 &&
            url.username.length === 0 &&
            url.password.length === 0
        );
    } catch {
        return false;
    }
}

// omni's own MCP tools: the daemon re-checks every call, so the hook passes them all.
const DUAL_CONTROL_OPERATIONS = new Set(OMNI_DUAL_TOOLS.map((name) => `mcp__omni_dual__${name}`));

function isPreAuthorityPlanningPath(candidate) {
    const normalized = String(candidate || '').replace(/\\/g, '/').replace(/^\.\//, '');
    if (normalized.startsWith('.omni/sdlc/') || normalized.startsWith('.omni/knowledge/')) {
        return true;
    }
    return (
        /^docs\/superpowers\/plans\/[a-zA-Z0-9._-]+\.md$/u.test(normalized) ||
        normalized.startsWith('.agents/skills/') ||
        normalized.startsWith('.codex/skills/') ||
        normalized.startsWith('.omni/skills/')
    );
}

function isDesignReady(workspaceRoot, fsImpl = fs) {
    const designPath = path.join(workspaceRoot, '.omni', 'sdlc', 'design-spec.md');
    try {
        if (!fsImpl.existsSync(designPath)) return false;
        const stat = fsImpl.statSync(designPath);
        return stat.isFile() && stat.size > 0;
    } catch {
        return true;
    }
}

function evaluatePreAuthorityPhase(input, workspaceRoot, fsImpl = fs) {
    if (!isDesignReady(workspaceRoot, fsImpl)) return null;

    if (input.hook_event_name === 'PreToolUse') {
        const classification = classifyTool(input.tool_name, input.tool_input, { workspaceRoot });
        const allowed = (
            classification.phaseOperation === 'planning' ||
            classification.phaseOperation === 'setup' ||
            classification.phaseOperation === 'control' ||
            (classification.classification === 'read' && classification.phaseOperation !== 'verification')
        );
        if (allowed) return {};
        return sanitizeOutput({
            hookSpecificOutput: {
                hookEventName: 'PreToolUse',
                permissionDecision: 'deny',
                permissionDecisionReason: classification.classification === 'denied'
                    ? classification.reason
                    : '[omni-blocked] Dual session required after design is ready; finish typed setup, call omni_dual_begin, and register the plan before source/build/browser mutation',
            },
        });
    }

    if (input.hook_event_name === 'PostToolUse') {
        const classification = classifyTool(input.tool_name, input.tool_input, { workspaceRoot });
        const allowed = (
            classification.phaseOperation === 'planning' ||
            classification.phaseOperation === 'setup' ||
            classification.phaseOperation === 'control' ||
            (classification.classification === 'read' && classification.phaseOperation !== 'verification')
        );
        if (allowed) return {};
        return sanitizeOutput({
            decision: 'block',
            reason: '[omni-blocked] source/build/browser mutation occurred before Dual authority was initialized',
            hookSpecificOutput: {
                hookEventName: 'PostToolUse',
                additionalContext: '[omni] Design is ready but Dual authority is absent. Final verification must reject this unowned mutation.',
            },
        });
    }

    if (input.hook_event_name === 'Stop') {
        return sanitizeOutput({
            systemMessage: '[omni] Dual authority is not initialized. Return to user or continue approved bootstrap; session remains unverified.',
        });
    }

    return null;
}

function classifySingleBashSegment(segmentStr, options = {}) {
    const trimmedCmd = String(segmentStr || '').trim();
    if (!trimmedCmd) {
        return {
            classification: 'denied',
            reason: '[omni-blocked] Bash command is empty or invalid',
            paths: [],
        };
    }

    const tokens = safeTokenizeBash(trimmedCmd);
    if (tokens.length === 0) {
        return {
            classification: 'denied',
            reason: '[omni-blocked] Bash command contains no executable tokens',
            paths: [],
        };
    }

    const prog = tokens[0].replace(/\\/g, '/');
    const progBase = path.posix.basename(prog).toLowerCase().replace(/\.exe$/, '');

    // Git inspection allowlist
    if (progBase === 'git') {
        const sub = tokens[1] ? tokens[1].toLowerCase() : '';
        const gitAllowlist = new Set([
            'status',
            'diff',
            'show',
            'log',
            'rev-parse',
            'branch',
            'ls-files',
            'symbolic-ref',
            'show-ref',
        ]);
        if (gitAllowlist.has(sub)) {
            // Deny execution escapes across all tokens
            const hasEscape = tokens.some((t) => {
                const lower = t.toLowerCase();
                return (
                    lower === '--ext-diff' ||
                    lower.startsWith('--ext-diff=') ||
                    lower === '--textconv' ||
                    lower.startsWith('--textconv=') ||
                    lower === '--output' ||
                    lower.startsWith('--output=') ||
                    lower === '--exec-path' ||
                    lower.startsWith('--exec-path=') ||
                    lower === '-c' ||
                    lower.startsWith('--config-env=') ||
                    lower.startsWith('--upload-pack=') ||
                    lower.startsWith('--receive-pack=')
                );
            });
            if (hasEscape) {
                return {
                    classification: 'denied',
                    reason: '[omni-blocked] git command contains forbidden flags or options',
                    paths: [],
                };
            }
            return { classification: 'read', paths: [] };
        }
        if (sub === 'init') {
            const hasEscape = tokens.some((t) => {
                const lower = t.toLowerCase();
                return (
                    lower === '--template' ||
                    lower.startsWith('--template=') ||
                    lower === '--exec-path' ||
                    lower.startsWith('--exec-path=') ||
                    lower === '-c' ||
                    lower.startsWith('--config-env=') ||
                    lower.startsWith('--upload-pack=') ||
                    lower.startsWith('--receive-pack=')
                );
            });
            if (hasEscape) {
                return {
                    classification: 'denied',
                    reason: '[omni-blocked] git command contains forbidden flags or options',
                    paths: [],
                };
            }
            return { classification: 'read', paths: [], phaseOperation: 'setup' };
        }
        return {
            classification: 'denied',
            reason: '[omni-blocked] git subcommand is not in the read allowlist',
            paths: [],
        };
    }

    // Search allowlist (rg / grep)
    if (progBase === 'rg' || progBase === 'grep') {
        const hasEscape = tokens.some((t) => {
            const lower = t.toLowerCase();
            return (
                lower === '--pre' ||
                lower.startsWith('--pre=') ||
                lower === '--pre-glob' ||
                lower.startsWith('--pre-glob=') ||
                lower === '--hostname-bin' ||
                lower.startsWith('--hostname-bin=')
            );
        });
        if (hasEscape) {
            return {
                classification: 'denied',
                reason: '[omni-blocked] search command contains forbidden flags or options',
                paths: [],
            };
        }
        return { classification: 'read', paths: [] };
    }

    // Read-only pipe filters
    if (READ_ONLY_PIPE_FILTERS.has(progBase)) {
        const hasEscape = tokens.some((t) => {
            const lower = t.toLowerCase();
            return lower === '-o' || lower.startsWith('--output') || lower.startsWith('-o=');
        });
        if (hasEscape) {
            return {
                classification: 'denied',
                reason: '[omni-blocked] pipe filter command contains forbidden output flags',
                paths: [],
            };
        }
        return { classification: 'read', paths: [] };
    }

    // PowerShell / file inspect allowlist
    if (progBase === 'get-content' || progBase === 'get-childitem' || progBase === 'select-string' || progBase === 'ls' || progBase === 'dir' || progBase === 'pwd') {
        return { classification: 'read', paths: [] };
    }

    // Node inspection/control allowlist
    if (progBase === 'node') {
        const sub = tokens[1] ? tokens[1].toLowerCase() : '';
        if (NODE_INSPECTION_FLAGS.has(sub)) {
            if ((sub === '-v' || sub === '--version') && tokens.length === 2) {
                return { classification: 'read', paths: [] };
            }
            if (tokens.length === 3 && !tokens[2].startsWith('-')) {
                return { classification: 'read', paths: [] };
            }
        }
        const normSub = path.posix.normalize(tokens[1] ? tokens[1].replace(/\\/g, '/') : '').replace(/^\.\//, '');
        if (normSub === 'bin/omni.js' || normSub === 'bin/omni') {
            if (tokens[2] === 'dual' && tokens[3] === 'setup' && tokens[4] === 'run') {
                const flags = tokens.slice(5);
                if (validateSetupFlags(flags)) {
                    return { classification: 'read', paths: [], phaseOperation: 'setup' };
                }
                return {
                    classification: 'denied',
                    reason: '[omni-blocked] setup command contains unsupported flags or arguments',
                    paths: [],
                };
            }
            if ((tokens[2] === 'skills' || tokens[2] === 'skill') && validateSkillsArgs(tokens.slice(3))) {
                return { classification: 'read', paths: [], phaseOperation: 'planning' };
            }
            if (validateDualInspectionArgs(tokens.slice(2))) {
                return { classification: 'read', paths: [], phaseOperation: 'control' };
            }
            if (validateDualRecoveryArgs(tokens.slice(2))) {
                return { classification: 'read', paths: [], phaseOperation: 'control' };
            }
            if (validateDualBootstrapArgs(tokens.slice(2))) {
                return { classification: 'read', paths: [], phaseOperation: 'control' };
            }
            if (tokens.length === 3 && tokens[2] === '--version') {
                return { classification: 'read', paths: [], phaseOperation: 'control' };
            }
        }
        return {
            classification: 'denied',
            reason: '[omni-blocked] Node execution must run through registered daemon authority',
            paths: [],
        };
    }

    // Package managers may inspect advisories, but may not run lifecycle scripts here.
    if (['npm', 'pnpm', 'yarn', 'bun', 'npx'].includes(progBase)) {
        const sub1 = tokens[1] ? tokens[1].toLowerCase() : '';

        if (progBase === 'npx') {
            if ((sub1 === 'skills' || sub1 === 'skill') && validateSkillsArgs(tokens.slice(2))) {
                return { classification: 'read', paths: [], phaseOperation: 'planning' };
            }
        }

        if (progBase === 'npm' && validatePackageAuditArgs(tokens)) {
            return { classification: 'read', paths: [], phaseOperation: 'verification' };
        }
        return {
            classification: 'denied',
            reason: '[omni-blocked] package scripts must run through registered daemon authority',
            paths: [],
        };
    }

    // Omni CLI inspection allowlist (exact omni dual setup run [flags])
    if (progBase === 'omni') {
        if (tokens[1] === 'dual' && tokens[2] === 'setup' && tokens[3] === 'run') {
            const flags = tokens.slice(4);
            if (validateSetupFlags(flags)) {
                return { classification: 'read', paths: [], phaseOperation: 'setup' };
            }
            return {
                classification: 'denied',
                reason: '[omni-blocked] omni setup command contains unsupported flags or arguments',
                paths: [],
            };
        }
        if ((tokens[1] === 'skills' || tokens[1] === 'skill') && validateSkillsArgs(tokens.slice(2))) {
            return { classification: 'read', paths: [], phaseOperation: 'planning' };
        }
        if (validateDualInspectionArgs(tokens.slice(1))) {
            return { classification: 'read', paths: [], phaseOperation: 'control' };
        }
        if (validateDualRecoveryArgs(tokens.slice(1))) {
            return { classification: 'read', paths: [], phaseOperation: 'control' };
        }
        if (validateDualBootstrapArgs(tokens.slice(1))) {
            return { classification: 'read', paths: [], phaseOperation: 'control' };
        }
        if (tokens.length === 2 && tokens[1] === '--version') {
            return { classification: 'read', paths: [], phaseOperation: 'control' };
        }
        return {
            classification: 'denied',
            reason: '[omni-blocked] omni command is not in the planning/setup allowlist',
            paths: [],
        };
    }

    return {
        classification: 'denied',
        reason: '[omni-blocked] Bash command is not in the read/verification allowlist',
        paths: [],
    };
}

function classifyTool(toolName, toolInput = {}, options = {}) {
    if (typeof toolName !== 'string' || toolName.trim().length === 0) {
        return {
            classification: 'denied',
            reason: '[omni-blocked] tool_name is empty or invalid',
            paths: [],
        };
    }

    const trimmedName = toolName.trim();

    // 1. apply_patch (and Edit / Write aliases)
    if (trimmedName === 'apply_patch' || trimmedName === 'Edit' || trimmedName === 'Write'
        || trimmedName === 'MultiEdit' || trimmedName === 'NotebookEdit') {
        // Claude Code's edit tools name one file instead of carrying a patch (SPEC-SQUAD-P4 V28).
        const filePath = trimmedName !== 'apply_patch' && toolInput
            && [toolInput.file_path, toolInput.notebook_path].find((value) => typeof value === 'string');
        if (filePath) {
            let validPath;
            try {
                validPath = cleanAndValidateRepoPath(filePath, options);
            } catch {
                return {
                    classification: 'denied',
                    reason: '[omni-blocked] edit target is outside the workspace or invalid',
                    paths: [],
                };
            }
            return {
                classification: 'write',
                paths: [validPath],
                phaseOperation: isPreAuthorityPlanningPath(validPath) ? 'planning' : 'source',
            };
        }
        const patchContent =
            (toolInput && (toolInput.command || toolInput.patch || toolInput.input || toolInput.content)) || '';
        let paths;
        try {
            paths = extractPatchPaths(patchContent, options);
        } catch (err) {
            return {
                classification: 'denied',
                reason: '[omni-blocked] invalid patch path or malformed patch',
                paths: [],
            };
        }

        if (!paths || paths.length === 0) {
            return {
                classification: 'denied',
                reason: '[omni-blocked] apply_patch missing valid file headers or malformed patch',
                paths: [],
            };
        }

        return {
            classification: paths.length > 1 ? 'execute' : 'write',
            paths,
            phaseOperation: paths.every(isPreAuthorityPlanningPath) ? 'planning' : 'source',
        };
    }

    // 2. Bash tool
    if (trimmedName === 'Bash') {
        const commandStr = (toolInput && (toolInput.command || toolInput.cmd || toolInput.script)) || '';
        if (typeof commandStr !== 'string' || commandStr.trim().length === 0) {
            return {
                classification: 'denied',
                reason: '[omni-blocked] Bash command is empty or invalid',
                paths: [],
            };
        }

        const segments = splitCompoundShellCommand(commandStr);
        if (!segments || segments.length === 0) {
            return {
                classification: 'denied',
                reason: '[omni-blocked] Bash command contains shell operators, chaining, or redirection',
                paths: [],
            };
        }

        const segmentResults = [];
        for (const segment of segments) {
            const res = classifySingleBashSegment(segment, options);
            if (res.classification === 'denied') {
                return res;
            }
            segmentResults.push(res);
        }

        if (segmentResults.length === 1) {
            return segmentResults[0];
        }

        const allRead = segmentResults.every((r) => r.classification === 'read');
        if (allRead) {
            const ops = new Set(segmentResults.map((r) => r.phaseOperation).filter(Boolean));
            if (ops.size > 1) {
                return {
                    classification: 'denied',
                    reason: '[omni-blocked] compound command mixes incompatible phase operations',
                    paths: [],
                };
            }
            let phaseOperation = ops.size === 1 ? [...ops][0] : undefined;
            if (ops.has('verification')) {
                phaseOperation = 'verification';
            }
            return {
                classification: 'read',
                paths: [],
                ...(phaseOperation ? { phaseOperation } : {}),
            };
        }

        return {
            classification: 'denied',
            reason: '[omni-blocked] Bash command is not in the read/verification allowlist',
            paths: [],
        };
    }

    // 3. MCP tool names: mcp__<server>__<toolName> or mcp__<toolName>
    if (trimmedName.startsWith('mcp__')) {
        if (DUAL_CONTROL_OPERATIONS.has(trimmedName)) {
            return { classification: 'read', paths: [], phaseOperation: 'control' };
        }

        if (MCP_READ_ONLY_TOOLS.has(trimmedName)) {
            if (MCP_BROWSER_CAPTURE_TOOLS.has(trimmedName)) {
                try {
                    if (extractMcpPaths(toolInput, options).length > 0) {
                        return {
                            classification: 'denied',
                            reason: '[omni-blocked] browser capture output paths require scoped write authority',
                            paths: [],
                        };
                    }
                } catch {
                    return {
                        classification: 'denied',
                        reason: '[omni-blocked] invalid browser capture output path or bounds exceeded',
                        paths: [],
                    };
                }
            }
            return { classification: 'read', paths: [] };
        }

        if (MCP_LOCAL_MUTATION_TOOLS.has(trimmedName)) {
            let paths;
            try {
                paths = extractMcpPaths(toolInput, options);
            } catch (err) {
                return {
                    classification: 'denied',
                    reason: '[omni-blocked] invalid MCP path or bounds exceeded',
                    paths: [],
                };
            }

            if (!paths || paths.length === 0) {
                return {
                    classification: 'denied',
                    reason: `[omni-blocked] mutating MCP tool requires declared paths`,
                    paths: [],
                };
            }

            return {
                classification: paths.length > 1 ? 'execute' : 'write',
                paths,
                phaseOperation: paths.every(isPreAuthorityPlanningPath) ? 'planning' : 'source',
            };
        }

        return {
            classification: 'denied',
            reason: '[omni-blocked] MCP tool is not in the exact local allowlist and lacks exact external authority',
            paths: [],
        };
    }

    return {
        classification: 'denied',
        reason: '[omni-blocked] unknown tool fail-closed',
        paths: [],
    };
}

function inferTask(tasks, leases, declaredPaths, activeAcceptanceCorrection = null) {
    if (!declaredPaths || !Array.isArray(declaredPaths) || declaredPaths.length === 0) {
        return {
            task: null,
            error: '[omni-blocked] mutating operation requires declared paths for task inference',
        };
    }

    if (activeAcceptanceCorrection && activeAcceptanceCorrection.legacy !== true) {
        const corrTaskId = activeAcceptanceCorrection.task_id || activeAcceptanceCorrection.taskId;
        const targetTask = tasks ? tasks[corrTaskId] : null;
        if (targetTask) {
            const allowed = (activeAcceptanceCorrection.allowed_files || activeAcceptanceCorrection.allowedFiles || []).map((f) => f.replace(/\\/g, '/'));
            const allFit = declaredPaths.every((p) => allowed.includes(p.replace(/\\/g, '/')));
            if (allFit) {
                return {
                    task: {
                        ...targetTask,
                        id: targetTask.id || targetTask.task_id || targetTask.taskId,
                        task_id: targetTask.task_id || targetTask.taskId || targetTask.id,
                        taskId: targetTask.taskId || targetTask.task_id || targetTask.id,
                        owner: 'codex',
                        allowed_files: activeAcceptanceCorrection.allowed_files || activeAcceptanceCorrection.allowedFiles,
                    },
                    isAcceptanceCorrection: true,
                };
            }
        }
    }

    const activeLeaseTaskIds = new Set();
    for (const lease of Object.values(leases || {})) {
        if (lease && lease.status === 'active' && (lease.task_id || lease.taskId)) {
            activeLeaseTaskIds.add(lease.task_id || lease.taskId);
        }
    }

    let candidates = [];
    for (const taskId of activeLeaseTaskIds) {
        const task = tasks ? tasks[taskId] : null;
        if (!task) continue;

        const allowed = (task.allowed_files || task.allowedFiles || []).map((f) => f.replace(/\\/g, '/'));
        const allFit = declaredPaths.every((p) => allowed.includes(p.replace(/\\/g, '/')));

        if (allFit) {
            candidates.push(task);
        }
    }

    if (candidates.length === 0) {
        for (const task of Object.values(tasks || {})) {
            if (!task || task.owner !== 'codex' || task.state !== 'ROUTED') continue;
            const allowed = (task.allowed_files || task.allowedFiles || []).map((f) => f.replace(/\\/g, '/'));
            const allFit = declaredPaths.every((p) => allowed.includes(p.replace(/\\/g, '/')));
            if (allFit) candidates.push(task);
        }
    }

    if (candidates.length === 0) {
        return {
            task: null,
            error: '[omni-blocked] no authorized task found for declared paths',
        };
    }

    if (candidates.length > 1) {
        const hasLeases = candidates.some((t) => activeLeaseTaskIds.has(t.task_id || t.taskId || t.id));
        if (hasLeases) {
            const ids = candidates.map((t) => t.task_id || t.taskId || t.id).join(', ');
            return {
                task: null,
                error: `[omni-blocked] ambiguous task match: multiple active tasks (${ids}) match declared paths`,
            };
        }

        // Disambiguate unleased routed tasks: prefer pending tasks and the most specific scope
        const pending = candidates.filter((t) => t.state !== 'TASK_VERIFIED');
        if (pending.length > 0) {
            pending.sort((a, b) => {
                const lenA = (a.allowed_files || a.allowedFiles || []).length;
                const lenB = (b.allowed_files || b.allowedFiles || []).length;
                return lenA - lenB;
            });
            const shortestLen = (pending[0].allowed_files || pending[0].allowedFiles || []).length;
            const tied = pending.filter((t) => (t.allowed_files || t.allowedFiles || []).length === shortestLen);
            if (tied.length === 1) {
                candidates = [tied[0]];
            } else {
                const ids = candidates.map((t) => t.task_id || t.taskId || t.id).join(', ');
                return {
                    task: null,
                    error: `[omni-blocked] ambiguous task match: multiple active tasks (${ids}) match declared paths`,
                };
            }
        } else {
            const ids = candidates.map((t) => t.task_id || t.taskId || t.id).join(', ');
            return {
                task: null,
                error: `[omni-blocked] ambiguous task match: multiple active tasks (${ids}) match declared paths`,
            };
        }
    }

    const matchedTask = candidates[0];
    const normalizedTask = {
        ...matchedTask,
        id: matchedTask.id || matchedTask.task_id || matchedTask.taskId,
        task_id: matchedTask.task_id || matchedTask.taskId || matchedTask.id,
        taskId: matchedTask.taskId || matchedTask.task_id || matchedTask.id,
    };

    return {
        task: normalizedTask,
        error: null,
    };
}

function boundString(str, maxLen = MAX_STRING_FIELD_LEN) {
    if (typeof str !== 'string') return '';
    return str.length > maxLen ? str.slice(0, maxLen) + '...' : str;
}

// The push path of the user inbox: unread messages for the orchestrator ride on
// SessionStart/UserPromptSubmit context and are acked via 'hook'. Any failure
// leaves them unread for the MCP tool or the next prompt.
async function inboxContext(client, sessionId) {
    if (!client || typeof client.inboxRead !== 'function') return '';
    try {
        const result = await client.inboxRead(sessionId, { to: 'orchestrator' });
        if (!Array.isArray(result?.messages) || !result.messages.length) return '';
        const { formatNotes } = require('./inbox');
        const { text, included } = formatNotes(result.messages);
        if (!included.length) return '';
        await client.inboxAck(sessionId, { to: 'orchestrator', via: 'hook', message_ids: included.map((message) => message.message_id) });
        return `\n\n${text}`;
    } catch {
        return '';
    }
}

function sanitizeOutput(output) {
    if (!output || typeof output !== 'object' || Array.isArray(output)) {
        return {};
    }

    const clean = {};

    if (typeof output.systemMessage === 'string') {
        clean.systemMessage = boundString(output.systemMessage);
    }

    if (typeof output.decision === 'string') {
        clean.decision = output.decision === 'block' ? 'block' : boundString(output.decision);
    }

    if (typeof output.reason === 'string') {
        clean.reason = boundString(output.reason);
    }

    if (output.hookSpecificOutput && typeof output.hookSpecificOutput === 'object' && !Array.isArray(output.hookSpecificOutput)) {
        const hookOut = {};
        const hso = output.hookSpecificOutput;
        if (typeof hso.hookEventName === 'string') {
            hookOut.hookEventName = boundString(hso.hookEventName, 50);
        }
        if (typeof hso.permissionDecision === 'string') {
            hookOut.permissionDecision = boundString(hso.permissionDecision, 50);
        }
        if (typeof hso.permissionDecisionReason === 'string') {
            hookOut.permissionDecisionReason = boundString(hso.permissionDecisionReason);
        }
        if (typeof hso.additionalContext === 'string') {
            hookOut.additionalContext = boundString(hso.additionalContext, MAX_CONTEXT_FIELD_LEN);
        }
        clean.hookSpecificOutput = hookOut;
    }

    return clean;
}

function serializeBoundedOutput(output) {
    const clean = sanitizeOutput(output);
    let json = JSON.stringify(clean);
    if (Buffer.byteLength(json, 'utf8') > MAX_STDOUT_BYTES) {
        const fallback = {
            systemMessage: '[omni-blocked] hook output exceeded limit',
        };
        json = JSON.stringify(fallback);
    }
    return json;
}

async function evaluateExternalHook(input, client, sessionId) {
    try {
        const status = await client.status(sessionId);
        const matches = Object.values(status.tasks || {}).filter((task) => exactExternalOperation(task, input.tool_name, input.tool_input));
        if (matches.length === 0 && classifyTool(input.tool_name, input.tool_input).classification === 'read') return null;
        const result = matches.length === 1 ? await client.evaluateHook(sessionId, {
            hook_event_name: input.hook_event_name, operation: 'external', owner: 'codex',
            task_id: matches[0].task_id || matches[0].taskId, tool_name: input.tool_name, tool_input: input.tool_input,
        }) : { decision: 'deny' };
        if (result.decision === 'allow' || result.permissionDecision === 'allow') return {};
    } catch { /* Lost authority is not permission to execute. */ }
    return sanitizeOutput(input.hook_event_name === 'PreToolUse' ? { hookSpecificOutput: {
        hookEventName: 'PreToolUse', permissionDecision: 'deny', permissionDecisionReason: '[omni-blocked] external operation not authorized or already reserved',
    } } : { decision: 'block', reason: '[omni-blocked] external observation lacks valid authority' });
}

const PRE_PLAN_STATES = new Set(['DISCOVERED', 'CAPABILITY_SAFE', 'INTERVIEWING']);

function failedTaskStopMessage(status) {
    if (Object.values(status?.leases || {}).some((lease) => lease.status === 'active' || lease.status === 'expired')) return null;

    // 1. Terminal quality cycle failures (attempt >= 3)
    const gates = status?.gates || {};
    for (const [gateId, gate] of Object.entries(gates)) {
        if (gateId.startsWith('quality-cycle-')) {
            const attempt = gate.details?.attempt || gate.attempt || 1;
            if (gate.status === 'FAILED' && attempt >= 3) {
                return `[omni-blocked] ${gateId} failed after ${attempt} attempts; quality cycle budget exhausted. Session remains unverified; no automatic retry.`;
            }
        }
    }

    // 2. Terminal acceptance correction failures (attempt >= 3)
    const corrections = status?.acceptance_corrections || status?.acceptanceCorrections || [];
    const failedCorrections = corrections.filter((c) => c.status === 'FAILED' && (c.attempt >= 3 || (c.details?.attempt || 0) >= 3));
    if (failedCorrections.length > 0) {
        const details = failedCorrections.map((c) => `${c.task_id || c.taskId}: acceptance correction attempt ${c.attempt} failed (${c.summary || 'failed'})`).join('; ');
        return `[omni-blocked] ${details}. Acceptance correction budget exhausted (max 3 attempts); session remains unverified; no automatic retry.`;
    }

    // 3. Task execution failures (FAILED, or NEEDS_FIX with attempt >= 3)
    const tasks = status?.tasks || {};
    const failed = Object.entries(tasks).filter(([, task]) => {
        const outcome = task.last_outcome || task.lastOutcome;
        if (!outcome) return false;
        if (outcome.status === 'FAILED') return true;
        if (outcome.status === 'NEEDS_FIX' && (outcome.attempt >= 3 || (task.correction?.attempt || 0) >= 3)) return true;
        return false;
    });
    const failedIds = new Set(failed.map(([id]) => id));
    const blocked = (id, seen = new Set()) => {
        if (failedIds.has(id)) return true;
        if (seen.has(id)) return false;
        seen.add(id);
        return (tasks[id]?.depends_on || []).some((dependency) => blocked(dependency, seen));
    };
    const pending = Object.entries(tasks).filter(([, task]) => task.state !== 'TASK_VERIFIED');
    if (!failed.length || !pending.length || !pending.every(([id]) => blocked(id))) return null;
    const details = failed.map(([id, task]) => {
        const outcome = task.last_outcome || task.lastOutcome;
        return `${id}: ${outcome.code || outcome.status}`;
    }).join('; ');
    return `[omni-blocked] ${details}. Execution failed; inspect preserved preparation/outcome artifacts and request bounded correction after resolving the cause. Session remains unverified; no automatic retry.`;
}

function findNearestWorkspaceRoot(cwd, fsImpl = fs) {
    if (!cwd || typeof cwd !== 'string') return null;

    let dir;
    try {
        dir = fsImpl.realpathSync?.native ? fsImpl.realpathSync.native(cwd) : (fsImpl.realpathSync ? fsImpl.realpathSync(cwd) : path.resolve(cwd));
    } catch {
        dir = path.resolve(cwd);
    }

    let depth = 0;
    while (depth < 50) {
        const discoveryFile = path.join(dir, '.omni', 'runtime', 'dual', 'daemon.json');
        const manifestFile = path.join(dir, '.omni', 'manifest.json');
        const authorityEvents = path.join(dir, '.omni', 'runs', 'dual-authority', 'events.ndjson');
        if (
            fsImpl.existsSync(discoveryFile) ||
            fsImpl.existsSync(manifestFile) ||
            fsImpl.existsSync(authorityEvents)
        ) {
            return dir;
        }
        const parent = path.dirname(dir);
        if (parent === dir) {
            break;
        }
        dir = parent;
        depth++;
    }

    return null;
}

function hasDurableAuthority(workspaceRoot, fsImpl = fs) {
    const eventsPath = path.join(workspaceRoot, '.omni', 'runs', 'dual-authority', 'events.ndjson');
    try {
        if (!fsImpl.existsSync(eventsPath)) return false;
        const stat = fsImpl.statSync(eventsPath);
        return stat.isFile() && stat.size > 0;
    } catch {
        return true;
    }
}

function deriveOwnerAndAction(status, health) {
    const state = (status && status.state) ? status.state : (health && health.session_state ? health.session_state : 'UNKNOWN');
    let currentOwner = 'none';
    let nextAction = 'plan registration';

    if (status && status.leases) {
        for (const lease of Object.values(status.leases)) {
            if (lease && lease.status === 'active') {
                currentOwner = lease.owner || 'codex';
                break;
            }
        }
    }

    const activeCorr = status && (status.active_acceptance_correction || status.activeAcceptanceCorrection);
    if (activeCorr) {
        currentOwner = 'codex';
        nextAction = `acceptance correction (${activeCorr.task_id || activeCorr.taskId}, attempt ${activeCorr.attempt || 1})`;
    } else if (state === 'DISCOVERED' || state === 'CAPABILITY_SAFE') {
        nextAction = 'plan registration';
    } else if (state === 'INTERVIEWING') {
        nextAction = 'interview / plan registration';
    } else if (state === 'PLANNED') {
        nextAction = 'task routing';
    } else if (state === 'EXECUTING') {
        const tasks = status?.tasks || {};
        const needsCorrection = Object.values(tasks).find((t) => {
            const outcome = t.last_outcome || t.lastOutcome;
            return outcome && outcome.status === 'NEEDS_FIX' && (outcome.attempt < 3 && (t.correction?.attempt || 0) < 3);
        });
        if (needsCorrection) {
            nextAction = `task correction (${needsCorrection.task_id || needsCorrection.taskId || needsCorrection.id})`;
        } else if (currentOwner !== 'none') {
            nextAction = `execute tasks (${currentOwner})`;
        } else {
            nextAction = 'task execution';
        }
    } else if (state === 'ACCEPTANCE') {
        nextAction = 'acceptance verification';
    } else if (state === 'VERIFIED') {
        nextAction = 'session complete';
    } else if (state === 'BLOCKED') {
        nextAction = 'user intervention required';
    }

    return { state, currentOwner, nextAction };
}

// `omni squad approve|auto`, `omni dual approve`, `omni dual session unblock`, any
// spelling of the binary, as a shell string or an argv array, and the raw
// `gate.decide` / `session.unblock` daemon RPCs.
const GATE_DECISION_PATTERN = /omni(?:-coder-kit)?(?:\.js)?["',\s]+(?:(?:squad|dual)["',\s]+(?:approve|auto)\b|dual["',\s]+session["',\s]+unblock\b)|gate\.decide|session\.unblock/i;

function isGateDecisionAttempt(toolInput) {
    let text;
    try { text = typeof toolInput === 'string' ? toolInput : JSON.stringify(toolInput); }
    catch { return false; }
    return typeof text === 'string' && GATE_DECISION_PATTERN.test(text);
}

async function evaluateHook(rawInput, deps = {}) {
    const {
        fsImpl = fs,
        createClient = createDaemonClient,
        timeoutMs = 500,
        platform = process.platform,
    } = deps;

    let input;
    try {
        input = validateHookInput(rawInput);
    } catch (err) {
        if (rawInput && typeof rawInput === 'object' && rawInput.hook_event_name === 'PreToolUse') {
            return sanitizeOutput({
                hookSpecificOutput: {
                    hookEventName: 'PreToolUse',
                    permissionDecision: 'deny',
                    permissionDecisionReason: `[omni-blocked] invalid hook input: ${err.message}`,
                },
            });
        }
        return sanitizeOutput({
            systemMessage: `[omni-blocked] invalid hook input: ${err.message}`,
        });
    }

    // SPEC-SQUAD-P3 §5.3 / V15: approving a gate or switching AUTO is the person's
    // call. Deny it for every tool, before any daemon lookup, so this rule can
    // never fall through to a fail-open path.
    if (input.hook_event_name === 'PreToolUse' && isGateDecisionAttempt(input.tool_input)) {
        return sanitizeOutput({
            hookSpecificOutput: {
                hookEventName: 'PreToolUse',
                permissionDecision: 'deny',
                permissionDecisionReason: '[omni-blocked] Chỉ người dùng được duyệt cổng hoặc gỡ block: hãy báo họ chạy `omni squad approve` (hoặc `omni dual session unblock`) trên terminal',
            },
        });
    }

    // A turn omni itself spawned (lib/dual/hook-nesting.js) is not the
    // orchestrator: no authority checks, no Stop continuation, no inbox ack.
    if ((deps.env || process.env)[NESTED_ENV] === '1') return {};

    // Single session mode isolation (T13): Single CLI mode bypasses Squad authority,
    // plan registration, and Stop continuation, while maintaining the human gate guard above.
    // It steps aside ({}) rather than answering 'allow': for claude an 'allow' would
    // auto-approve every tool past the CLI's own permission prompts.
    const isSingleMode = input.session_mode === 'single' || process.env.OMNI_SESSION_MODE === 'single';
    if (isSingleMode) return {};

    const nearestRoot = findNearestWorkspaceRoot(input.cwd, fsImpl);
    const workspaceRoot = nearestRoot || path.resolve(input.cwd);
    const durableAuthority = hasDurableAuthority(workspaceRoot, fsImpl);
    const preAuthorityPhase = !durableAuthority
        ? evaluatePreAuthorityPhase(input, workspaceRoot, fsImpl)
        : null;

    let client = null;
    try {
        client = createClient({
            workspaceRoot,
            timeoutMs,
            fsImpl,
        });
    } catch {
        client = null;
    }

    let health = null;
    if (client) {
        try {
            health = await client.health();
        } catch {
            health = null;
        }
    }

    // Bootstrap daemon on session start or retry on the first submitted prompt.
    if (
        (!health || health.status !== 'healthy') &&
        (input.hook_event_name === 'SessionStart' || input.hook_event_name === 'UserPromptSubmit')
    ) {
        const spawnImpl = deps.spawn || deps.spawnImpl || spawn;
        try {
            const daemonEntrypoint = path.resolve(__dirname, '..', '..', 'bin', 'omni-daemon.js');
            spawnDaemonProcess({
                workspaceRoot,
                daemonEntrypoint,
                spawnImpl,
                platform,
            });
            if (client && typeof client.waitForHealthy === 'function') {
                const waitTimeout = deps.bootstrapTimeoutMs !== undefined ? deps.bootstrapTimeoutMs : 10000;
                health = await client.waitForHealthy({ timeoutMs: waitTimeout, intervalMs: 50 });
            }
        } catch {
            health = null;
        }
    }

    // A daemon left from before an omni upgrade runs old code: restart it while idle,
    // otherwise tell the person (session start and prompts only, never per tool).
    let staleNote = null;
    if (health && health.status === 'healthy' && (input.hook_event_name === 'SessionStart' || input.hook_event_name === 'UserPromptSubmit')) {
        const spawnImpl = deps.spawn || deps.spawnImpl || spawn;
        const freshness = await ensureFreshDaemon({ client, health, ...(deps.buildId ? { buildId: deps.buildId } : {}),
            spawnDaemon: () => spawnDaemonProcess({ workspaceRoot, daemonEntrypoint: path.resolve(__dirname, '..', '..', 'bin', 'omni-daemon.js'), spawnImpl, platform }) });
        health = freshness.health;
        if (freshness.state === 'stale-busy') staleNote = '[omni] The omni daemon is running older code than this omni; it restarts by itself once no task is running.';
        if (freshness.state === 'restart-failed') staleNote = '[omni] The omni daemon runs older code and could not be restarted: run "omni dual daemon stop" in this project.';
    }

    // Handle daemon loss / unavailable
    if (!health || health.status !== 'healthy') {
        if (!durableAuthority) {
            if (preAuthorityPhase !== null) {
                return preAuthorityPhase;
            }
            if (
                input.hook_event_name === 'PreToolUse' ||
                input.hook_event_name === 'PostToolUse' ||
                input.hook_event_name === 'Stop'
            ) {
                return {};
            }
        }

        if (input.hook_event_name === 'PreToolUse') {
            const classification = classifyTool(input.tool_name, input.tool_input, { workspaceRoot });
            if (classification.classification === 'read') {
                return {};
            }
            return sanitizeOutput({
                hookSpecificOutput: {
                    hookEventName: 'PreToolUse',
                    permissionDecision: 'deny',
                    permissionDecisionReason: '[omni-blocked] Dual daemon is not running or unreachable',
                },
            });
        }

        if (input.hook_event_name === 'PostToolUse') {
            const classification = classifyTool(input.tool_name, input.tool_input, { workspaceRoot });
            if (classification.classification === 'read') {
                return {};
            }
            return sanitizeOutput({
                decision: 'block',
                reason: '[omni-blocked] tool execution observed while Dual daemon is unavailable (action already executed)',
                hookSpecificOutput: {
                    hookEventName: 'PostToolUse',
                    additionalContext: '[omni] Tool executed while daemon unavailable. Final fingerprint gate will reject unverifiable changes.',
                },
            });
        }

        if (input.hook_event_name === 'SessionStart') {
            return sanitizeOutput({
                systemMessage: '[omni] Dual daemon is not running. AUTO authority disabled.',
            });
        }

        if (input.hook_event_name === 'UserPromptSubmit') {
            return {};
        }

        if (input.hook_event_name === 'Stop') {
            return sanitizeOutput({
                systemMessage: '[omni-blocked] Dual daemon is not running or unavailable. Stopping turn.',
            });
        }

        return {};
    }

    const omniSessionId = health.session_id;

    if (
        !omniSessionId &&
        !durableAuthority &&
        (
            input.hook_event_name === 'PreToolUse' ||
            input.hook_event_name === 'PostToolUse' ||
            input.hook_event_name === 'Stop'
        )
    ) {
        return preAuthorityPhase !== null ? preAuthorityPhase : {};
    }

    // Dispatch by hook event name
    switch (input.hook_event_name) {
        case 'SessionStart': {
            if (omniSessionId) {
                let status;
                try {
                    status = await client.status(omniSessionId);
                } catch {
                    status = null;
                }
                const { state, currentOwner, nextAction } = deriveOwnerAndAction(status, health);
                const revision = (status && status.plan_revision) ? status.plan_revision : 1;
                const notes = await inboxContext(client, omniSessionId);
                return sanitizeOutput({
                    ...(staleNote ? { systemMessage: staleNote } : {}),
                    hookSpecificOutput: {
                        hookEventName: 'SessionStart',
                        additionalContext: `[omni] Dual AUTO session active: session_id=${omniSessionId}, state=${state}, plan_revision=${revision}, owner=${currentOwner}, next_action=${nextAction}${notes}`,
                    },
                });
            }
            return sanitizeOutput({
                ...(staleNote ? { systemMessage: staleNote } : {}),
                hookSpecificOutput: {
                    hookEventName: 'SessionStart',
                    additionalContext: '[omni] Dual daemon running. No active Dual session initialized.',
                },
            });
        }

        case 'UserPromptSubmit': {
            if (omniSessionId) {
                const notes = await inboxContext(client, omniSessionId);
                return sanitizeOutput({
                    ...(staleNote ? { systemMessage: staleNote } : {}),
                    hookSpecificOutput: {
                        hookEventName: 'UserPromptSubmit',
                        additionalContext: `[omni] Dual authority active: session_id=${omniSessionId}, state=${health.session_state || 'active'}${notes}`,
                    },
                });
            }
            return sanitizeOutput({
                ...(staleNote ? { systemMessage: staleNote } : {}),
                hookSpecificOutput: {
                    hookEventName: 'UserPromptSubmit',
                    additionalContext: '[omni] Dual daemon running. No active Dual session initialized.',
                },
            });
        }

        case 'PreToolUse': {
            if (input.tool_name.startsWith('mcp__stitch__') && omniSessionId) {
                const external = await evaluateExternalHook(input, client, omniSessionId);
                if (external !== null) return external;
            }
            const classification = classifyTool(input.tool_name, input.tool_input, { workspaceRoot });

            if (classification.classification === 'denied') {
                return sanitizeOutput({
                    hookSpecificOutput: {
                        hookEventName: 'PreToolUse',
                        permissionDecision: 'deny',
                        permissionDecisionReason: classification.reason || '[omni-blocked] tool denied fail-closed',
                    },
                });
            }

            if (classification.classification === 'read') {
                if (!omniSessionId) {
                    return {};
                }
                try {
                    const evalRes = await client.evaluateHook(omniSessionId, {
                        hook_event_name: 'PreToolUse',
                        operation: 'read',
                    });
                    if (evalRes.permissionDecision === 'allow' || evalRes.decision === 'allow') {
                        return {};
                    }
                    return sanitizeOutput({
                        hookSpecificOutput: {
                            hookEventName: 'PreToolUse',
                            permissionDecision: 'deny',
                            permissionDecisionReason: evalRes.permissionDecisionReason || evalRes.reason || '[omni-blocked] read operation denied',
                        },
                    });
                } catch (err) {
                    return sanitizeOutput({
                        hookSpecificOutput: {
                            hookEventName: 'PreToolUse',
                            permissionDecision: 'deny',
                            permissionDecisionReason: `[omni-blocked] daemon read evaluation failed: ${err.message}`,
                        },
                    });
                }
            }

            // Write / Execute mutation
            if (!omniSessionId) {
                return sanitizeOutput({
                    hookSpecificOutput: {
                        hookEventName: 'PreToolUse',
                        permissionDecision: 'deny',
                        permissionDecisionReason: '[omni-blocked] no active Dual session for mutating tool',
                    },
                });
            }

            let status;
            try {
                status = await client.status(omniSessionId);
            } catch (err) {
                return sanitizeOutput({
                    hookSpecificOutput: {
                        hookEventName: 'PreToolUse',
                        permissionDecision: 'deny',
                        permissionDecisionReason: `[omni-blocked] failed to query session status: ${err.message}`,
                    },
                });
            }

            if (status.state === 'BLOCKED') {
                return sanitizeOutput({
                    hookSpecificOutput: {
                        hookEventName: 'PreToolUse',
                        permissionDecision: 'deny',
                        permissionDecisionReason: '[omni-blocked] session is BLOCKED',
                    },
                });
            }

            if (classification.phaseOperation === 'planning') {
                return {};
            }

            const activeCorrection = status.active_acceptance_correction || status.activeAcceptanceCorrection;
            if (status.state === 'ACCEPTANCE' && !activeCorrection) {
                return sanitizeOutput({
                    hookSpecificOutput: {
                        hookEventName: 'PreToolUse',
                        permissionDecision: 'deny',
                        permissionDecisionReason: '[omni-blocked] mutations in ACCEPTANCE phase require an active authorized acceptance correction',
                    },
                });
            }
            if (status.state === 'VERIFIED') {
                return sanitizeOutput({
                    hookSpecificOutput: {
                        hookEventName: 'PreToolUse',
                        permissionDecision: 'deny',
                        permissionDecisionReason: '[omni-blocked] session is already VERIFIED, mutations are not permitted',
                    },
                });
            }
            const match = inferTask(status.tasks, status.leases, classification.paths, activeCorrection);
            if (match.error || !match.task) {
                // Before a plan exists the orchestrator must plan, not stop: name the step.
                const prePlanHint = PRE_PLAN_STATES.has(status.state) && Object.keys(status.tasks || {}).length === 0
                    ? `. Session is ${status.state} with no plan: write the planning artifacts and run \`omni dual bootstrap --json\` as .omni/workflows/dual-controller.md describes; source writes open once bootstrap routes a task that owns these paths`
                    : '';
                return sanitizeOutput({
                    hookSpecificOutput: {
                        hookEventName: 'PreToolUse',
                        permissionDecision: 'deny',
                        permissionDecisionReason: (match.error || '[omni-blocked] no matching task found') + prePlanHint,
                    },
                });
            }

            try {
                const evalRes = await client.evaluateHook(omniSessionId, {
                    hook_event_name: 'PreToolUse',
                    operation: classification.paths.length > 1 ? 'execute' : 'write',
                    task_id: match.task.id,
                    owner: 'codex',
                    file_path: classification.paths[0],
                    declared_paths: classification.paths,
                });

                if (evalRes.permissionDecision === 'allow' || evalRes.decision === 'allow') {
                    return {};
                }

                return sanitizeOutput({
                    hookSpecificOutput: {
                        hookEventName: 'PreToolUse',
                        permissionDecision: 'deny',
                        permissionDecisionReason: evalRes.permissionDecisionReason || evalRes.reason || '[omni-blocked] mutation denied by daemon',
                    },
                });
            } catch (err) {
                return sanitizeOutput({
                    hookSpecificOutput: {
                        hookEventName: 'PreToolUse',
                        permissionDecision: 'deny',
                        permissionDecisionReason: `[omni-blocked] daemon evaluation error: ${err.message}`,
                    },
                });
            }
        }

        case 'PostToolUse': {
            if (input.tool_name.startsWith('mcp__stitch__') && omniSessionId) {
                const external = await evaluateExternalHook(input, client, omniSessionId);
                if (external !== null) return external;
            }
            const classification = classifyTool(input.tool_name, input.tool_input, { workspaceRoot });
            if (classification.classification === 'read') {
                return {};
            }

            if (classification.classification === 'denied') {
                return sanitizeOutput({
                    decision: 'block',
                    reason: '[omni-blocked] unverified or denied tool execution detected (action already executed)',
                    hookSpecificOutput: {
                        hookEventName: 'PostToolUse',
                        additionalContext: '[omni] Unverified or denied tool executed. Final fingerprint gate will reject unverifiable changes.',
                    },
                });
            }

            if (classification.classification === 'write' || classification.classification === 'execute') {
                if (!omniSessionId) {
                    return sanitizeOutput({
                        decision: 'block',
                        reason: '[omni-blocked] mutation observed without active Dual session (action already executed)',
                        hookSpecificOutput: {
                            hookEventName: 'PostToolUse',
                            additionalContext: '[omni] Mutation observed outside active Dual session. Final fingerprint gate will reject unverifiable changes.',
                        },
                    });
                }

                let status;
                try {
                    status = await client.status(omniSessionId);
                } catch {
                    status = null;
                }

                if (!status) {
                    return sanitizeOutput({
                        decision: 'block',
                        reason: '[omni-blocked] failed to verify session status post-tool (action already executed)',
                        hookSpecificOutput: {
                            hookEventName: 'PostToolUse',
                            additionalContext: '[omni] Session status verification failed. Final fingerprint gate will reject unverifiable changes.',
                        },
                    });
                }

                if (status.state === 'BLOCKED') {
                    return sanitizeOutput({
                        decision: 'block',
                        reason: '[omni-blocked] mutation observed on BLOCKED session (action already executed)',
                        hookSpecificOutput: {
                            hookEventName: 'PostToolUse',
                            additionalContext: '[omni] Mutation observed while session is BLOCKED. Final fingerprint gate will reject unverifiable changes.',
                        },
                    });
                }

                if (classification.phaseOperation === 'planning') {
                    return {};
                }

                const activeCorrection = status.active_acceptance_correction || status.activeAcceptanceCorrection;
                const match = inferTask(status.tasks, status.leases, classification.paths, activeCorrection);
                if (match.error || !match.task || match.task.owner !== 'codex') {
                    const violationMsg = match.error ? 'task matching failed' : (match.task ? `task ${match.task.id} is ${match.task.owner === 'agy' ? 'AGY_OWNED' : match.task.owner}` : 'unauthorized path');
                    return sanitizeOutput({
                        decision: 'block',
                        reason: `[omni-blocked] scope or owner violation detected post-tool (action already executed)`,
                        hookSpecificOutput: {
                            hookEventName: 'PostToolUse',
                            additionalContext: `[omni] Scope/owner violation detected post-tool execution: ${violationMsg}. Final fingerprint gate will reject unverifiable changes.`,
                        },
                    });
                }

                return {};
            }

            return {};
        }

        case 'Stop': {
            if (!omniSessionId) {
                return sanitizeOutput({
                    systemMessage: '[omni-blocked] No active Dual session. Stopping turn.',
                });
            }

            let status;
            try {
                status = await client.status(omniSessionId);
            } catch {
                status = null;
            }

            if (status && status.state === 'BLOCKED') {
                const blockReason = (status.blocked && status.blocked.reason) ? status.blocked.reason : 'user intervention required';
                return sanitizeOutput({
                    systemMessage: `[omni-blocked] Dual session is BLOCKED: ${blockReason}. Turn completed.`,
                });
            }

            // Before a plan exists there is no unfinished work to continue: the
            // user may only be greeting or still answering the interview. Forcing
            // a continuation here makes the orchestrator invent work or block the
            // session. Return the turn to the user instead.
            if (status && PRE_PLAN_STATES.has(status.state)
                && Object.keys(status.tasks || {}).length === 0) {
                return sanitizeOutput({
                    systemMessage: `[omni] Dual session ${status.state}: no plan registered yet. Turn returned to the user.`,
                });
            }

            let completion;
            const failureMessage = failedTaskStopMessage(status);
            if (failureMessage) return sanitizeOutput({ systemMessage: failureMessage });
            try {
                // Completion measures source/snapshot integrity; its execution
                // budget must not inherit the short daemon health-probe budget.
                completion = await client.evaluateCompletion(omniSessionId, {}, { timeoutMs: 10000 });
            } catch (err) {
                return sanitizeOutput({
                    systemMessage: `[omni-blocked] Failed to evaluate completion: ${err.message}. Stopping turn.`,
                });
            }

            if (completion && completion.verified === true) {
                return {};
            }

            const blockerDetails = (completion && completion.blockers && completion.blockers.length > 0)
                ? completion.blockers.join('; ')
                : 'tasks or acceptance gates incomplete';

            if (input.stop_hook_active === true) {
                return sanitizeOutput({
                    systemMessage: `[omni-blocked] Dual AUTO session still incomplete after continuation: ${blockerDetails}. Stopping loop for user inspection.`,
                });
            }

            return sanitizeOutput({
                decision: 'block',
                reason: `[omni] Dual AUTO session incomplete: ${blockerDetails}. Continue execution to complete pending tasks/gates.`,
            });
        }

        default:
            return {};
    }
}

module.exports = {
    isGateDecisionAttempt,
    DualHookBridgeError,
    ALLOWED_EVENT_NAMES,
    validateHookInput,
    cleanAndValidateRepoPath,
    extractPatchPaths,
    extractMcpPaths,
    extractEventHint,
    classifyTool,
    inferTask,
    sanitizeOutput,
    serializeBoundedOutput,
    findNearestWorkspaceRoot,
    hasDurableAuthority,
    isDesignReady,
    isPreAuthorityPlanningPath,
    quoteWindowsCommandLineArg,
    spawnDaemonProcess,
    failedTaskStopMessage,
    deriveOwnerAndAction,
    evaluateHook,
};
