// CLI check doubles: sign-in status and model catalog scans. The state comes
// from `omni-check` in the private provider directory: empty means signed in;
// `signed-out`, `hang`, `scan-fail` and `v2` change the answers.

static void check_state(const char *exe, char *state, size_t size) {
    const char *config = strstr(exe, "codex") ? ".codex" :
                         strstr(exe, "claude") ? ".claude" : ".gemini";
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s/omni-check", getenv("HOME"), config);
    state[0] = 0;
    FILE *file = fopen(path, "r");
    if (!file) return;
    size_t n = fread(state, 1, size - 1, file);
    state[n] = 0;
    fclose(file);
}

static int has_arg(int argc, char **argv, const char *arg) {
    for (int i = 1; i < argc; i++) if (!strcmp(argv[i], arg)) return 1;
    return 0;
}

static int read_line(char *line, size_t size) {
    size_t n = 0;
    while (n < size - 1 && fread(line + n, 1, 1, stdin) == 1) {
        if (line[n++] == '\n') break;
    }
    line[n] = 0;
    return n > 0;
}

static int codex_app_server(const char *state) {
    char line[8192];
    while (read_line(line, sizeof(line))) {
        int id = 0;
        const char *field = strstr(line, "\"id\":");
        if (field) sscanf(field + 5, "%d", &id);
        if (strstr(line, "\"initialize\"")) {
            printf("{\"id\":%d,\"result\":{}}\n", id);
        } else if (strstr(line, "\"model/list\"")) {
            if (strstr(state, "scan-fail"))
                printf("{\"id\":%d,\"error\":{\"message\":\"RAW-MARKER down\"}}\n", id);
            else if (!strstr(line, "\"cursor\""))
                printf("{\"id\":%d,\"result\":{\"data\":["
                       "{\"model\":\"gpt-6.1-sol\",\"displayName\":\"GPT-6.1 Sol\",\"isDefault\":true,"
                       "\"description\":\"RAW-MARKER\",\"supportedReasoningEfforts\":"
                       "[{\"reasoningEffort\":\"low\"},{\"reasoningEffort\":\"high\"}],"
                       "\"defaultReasoningEffort\":\"high\"},"
                       "{\"model\":\"secret-preview\",\"hidden\":true}],\"nextCursor\":\"p2\"}}\n", id);
            else
                printf("{\"id\":%d,\"result\":{\"data\":[{\"model\":\"gpt-6-mini\"}],\"nextCursor\":null}}\n", id);
        }
        fflush(stdout);
    }
    return 0;
}

static int claude_list_models(const char *state) {
    char line[8192];
    if (!read_line(line, sizeof(line)) || !strstr(line, "list_models")) return 5;
    // The probe never sends a user message, so no turn may follow.
    puts("{\"type\":\"system\",\"note\":\"RAW-MARKER\"}");
    if (strstr(state, "scan-fail"))
        puts("{\"type\":\"control_response\",\"response\":{\"request_id\":\"omni-list-models\",\"subtype\":\"error\"}}");
    else
        puts("{\"type\":\"control_response\",\"response\":{\"request_id\":\"omni-list-models\","
             "\"subtype\":\"success\",\"response\":{\"models\":["
             "{\"value\":\"default\",\"resolvedModel\":\"claude-opus-5-5\"},"
             "{\"value\":\"opus\",\"displayName\":\"Opus\",\"resolvedModel\":\"claude-opus-5-5\","
             "\"description\":\"RAW-MARKER\",\"supportsEffort\":true,"
             "\"supportedEffortLevels\":[\"low\",\"medium\",\"high\"]},"
             "{\"value\":\"sonnet\",\"displayName\":\"Sonnet\",\"resolvedModel\":\"claude-sonnet-5-5\"}]}}}");
    fflush(stdout);
    while (read_line(line, sizeof(line))) {
        if (strstr(line, "\"user\"")) return 6;
    }
    return 0;
}

// -1 when this invocation is not a check or a scan.
static int cli_check(int argc, char **argv) {
    const char *exe = argv[0];
    char state[64];
    check_state(exe, state, sizeof(state));
    int codex = strstr(exe, "codex") != 0, claude = strstr(exe, "claude") != 0;
    if (argc == 2 && !strcmp(argv[1], "--version") && strstr(state, "bad-editor")) {
        puts(claude ? "2.1.347 (Claude Code)" : "agy 1.5.0");
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "--version") && strstr(state, "v2")) {
        puts("offline 2.0");
        return 0;
    }
    if (argc == 3 && ((!strcmp(argv[1], "login") &&
                       (!strcmp(argv[2], "status") || !strcmp(argv[2], "--status"))) ||
                      (!strcmp(argv[1], "auth") && !strcmp(argv[2], "status")))) {
        if (strstr(state, "hang")) { sleep(60); return 0; }
        if (strstr(state, "unknown")) { puts("Unexpected status"); return 2; }
        int out = strstr(state, "signed-out") != 0;
        if (codex) fputs(out ? "Not logged in\n" : "Logged in using ChatGPT\n", out ? stderr : stdout);
        else if (claude) puts(out ? "{\"loggedIn\":false}" : "{\"loggedIn\":true,\"authMethod\":\"claude.ai\"}");
        return out;
    }
    if (argc == 2 && !strcmp(argv[1], "models") && !codex && !claude) {
        if (strstr(state, "scan-fail")) { fputs("RAW-MARKER failed\n", stderr); return 3; }
        puts("Fetching available models...\n"
             "gemini-3.8-flash-high\tGemini 3.8 Flash (high)\n"
             "gemini-3.1-pro\tGemini 3.1 Pro\n"
             "claude-sonnet-4-6\tClaude Sonnet 4.6");
        return 0;
    }
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--effort") || strstr(argv[i], "model_reasoning_effort=")) {
            // Record the effort flag of a turn so tests can see what reached the CLI.
            char path[1024];
            snprintf(path, sizeof(path), "%s/%s/omni-effort", getenv("HOME"),
                     codex ? ".codex" : claude ? ".claude" : ".gemini");
            FILE *log = fopen(path, "a");
            if (!log) return 43;
            fprintf(log, "%s %s\n", argv[i], i + 1 < argc ? argv[i + 1] : "");
            fclose(log);
            break;
        }
    }
    if (codex && has_arg(argc, argv, "app-server")) return codex_app_server(state);
    if (claude && has_arg(argc, argv, "-p") && has_arg(argc, argv, "--input-format"))
        return claude_list_models(state);
    return -1;
}
