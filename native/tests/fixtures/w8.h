// An archive-specific Lead and two scoped editors. Only the CLI receives
// the prompts. The fixture never opens the project or invokes a tool.
static int w8_archive(const char *p, int mode) {
    if (strstr(p, "Omni discovery / design")) {
        reply("{\"goal\":\"w8-archive\",\"approach\":\"Clarify two diagnostics\","
              "\"acceptance\":\"Only the two approved messages change\"}", 1);
        return 0;
    }
    if (strstr(p, "Design the dependency graph")) {
        reply("{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"Clarify empty journal\","
              "\"depends_on\":[],\"writes\":[\"lib/dual/daemon-server.js\"]},"
              "{\"id\":\"b\",\"worker\":\"Frontend\",\"task\":\"Clarify stale phase\","
              "\"depends_on\":[],\"writes\":[\"lib/dual/authority-store.js\"]}]}", 1);
        return 0;
    }
    if (strstr(p, "Judge this candidate")) {
        if (!strstr(p, "events.ndjson has no events") ||
            !strstr(p, "Phase targets a stale candidate")) return 115;
        return w7(p, mode);
    }
    int a = strstr(p, "daemon-server.js") != NULL;
    if (a == (strstr(p, "authority-store.js") != NULL)) return 116;
    const char *path = a ? "lib/dual/daemon-server.js" : "lib/dual/authority-store.js";
    const char *old = a ? "events.ndjson is empty" : "Phase does not target current candidate";
    const char *next = a ? "events.ndjson has no events" : "Phase targets a stale candidate";
    const char *header = strstr(p, "W5 snapshot ");
    char token[65], out[1024];
    if (!header || sscanf(header, "W5 snapshot %64[a-f0-9]", token) != 1) return 117;
    if (strstr(p, "W5 call 2")) {
        if (strstr(p, old)) return 118;
        snprintf(out, sizeof(out), "{\"op\":\"search\",\"snapshot\":\"%s\",\"query\":\"%s\"}",
                 token, a ? "events.ndjson is" : "Phase does not target");
    } else {
        const char *hits = strstr(p, mode == 2 ? "\\\"matches\\\":[{" : "\"matches\":[{");
        const char *pos = hits ? strstr(hits, mode == 2 ? "\\\"offset\\\":" : "\"offset\":") : NULL;
        int offset;
        if (!pos || sscanf(pos, mode == 2 ? "\\\"offset\\\":%d" : "\"offset\":%d", &offset) != 1
            || offset <= 32768) return 119;
        if (strstr(p, "W5 call 3")) {
            if (strstr(p, old)) return 120;
            snprintf(out, sizeof(out), "{\"op\":\"read\",\"snapshot\":\"%s\","
                     "\"path\":\"%s\",\"offset\":%d,\"bytes\":64}", token, path, offset);
        } else {
            if (!strstr(p, old)) return 121;
            snprintf(out, sizeof(out), "{\"op\":\"patch\",\"snapshot\":\"%s\",\"summary\":\"Updated diagnostic\","
                     "\"edits\":[{\"path\":\"%s\",\"offset\":%d,\"old\":\"%s\",\"new\":\"%s\"}]}",
                     token, path, offset, old, next);
        }
    }
    reply(out, mode);
    return 0;
}
