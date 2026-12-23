/* K1 offline double. It reads only stdin and its disposable provider state.
 * Prompt captures are test observations, never Core journal content. */
static int project_read(const char *prompt) {
    char path[4096], raw[4096];
    int call = 0;
    snprintf(path, sizeof(path), "%s/.codex/k1-count", getenv("HOME"));
    FILE *f = fopen(path, "r");
    if (f) { char count[32]; size_t used=fread(count,1,sizeof(count)-1,f); count[used]=0; sscanf(count, "%d", &call); fclose(f); }
    f = fopen(path, "w");
    if (!f) return 91;
    fprintf(f, "%d", ++call); fclose(f);
    snprintf(path, sizeof(path), "%s/.codex/k1-prompt-%d", getenv("HOME"), call);
    f = fopen(path, "w");
    if (!f) return 92;
    fputs(prompt, f); fclose(f);
    if (strstr(prompt, "k1-hold-first") || (call == 2 && strstr(prompt, "k1-hold-second"))) sleep(8);
    if (strstr(prompt, "Omni discovery / design") && call>1) { reply("{\"goal\":\"K1 design\",\"approach\":\"Bounded reads\",\"acceptance\":\"Human review\"}",1); return 0; }
    if (!strstr(prompt, "Omni discovery / design") && strstr(prompt, "k1-golden")) { reply("{\"reply\":\"k1-ok\"}", 1); return 0; }
    if (call > 1 && !strstr(prompt, "k1-repeat")) {
        reply("{\"reply\":\"k1-ok\"}", 1); return 0;
    }
    if (strstr(prompt, "k1-batch")) reply("{\"read\":[{\"file\":\"a.js\",\"from\":1,\"lines\":1},{\"file\":\"missing.rs\"},{\"file\":\"b.js\"}]}",1);
    else if (strstr(prompt, "k1-mixed")) reply("{\"read\":[{\"file\":\"a.js\"}],\"reply\":\"approved\"}",1);
    else if (strstr(prompt, "k1-duplicate")) reply("{\"read\":[],\"read\":[{\"file\":\"a.js\"}]}",1);
    else if (strstr(prompt, "k1-unknown")) reply("{\"read\":[{\"file\":\"a.js\",\"execute\":true}]}",1);
    else if (strstr(prompt, "k1-search-secret")) reply("{\"read\":[{\"search\":\"password=synthetic-k1-value\"}]}",1);
    else if (strstr(prompt, "k1-seven")) reply("{\"read\":[{\"file\":\"a.js\"},{\"file\":\"a.js\"},{\"file\":\"a.js\"},{\"file\":\"a.js\"},{\"file\":\"a.js\"},{\"file\":\"a.js\"},{\"file\":\"a.js\"}]}",1);
    else if (strstr(prompt, "k1-list")) reply("{\"read\":[{\"list\":\"src\"}]}",1);
    else if (strstr(prompt, "k1-search")) reply("{\"read\":[{\"search\":\"checkout\"}]}",1);
    else if (strstr(prompt, "k1-range-zero")) reply("{\"read\":[{\"file\":\"a.js\",\"from\":0,\"lines\":1}]}",1);
    else if (strstr(prompt, "k1-range-large")) reply("{\"read\":[{\"file\":\"a.js\",\"from\":1,\"lines\":401}]}",1);
    else if (strstr(prompt, "k1-range")) reply("{\"read\":[{\"file\":\"a.js\",\"from\":2,\"lines\":1}]}",1);
    else {
        char name[256];
        snprintf(name, sizeof(name), "a.js");
        const char *p = strstr(prompt, "k1-file:");
        if (p) sscanf(p, "k1-file:%255[A-Za-z0-9_./-]", name);
        snprintf(raw,sizeof(raw),"{\"read\":[{\"file\":\"%s\",\"from\":1,\"lines\":400}]}", name);
        reply(raw,1);
    }
    return 0;
}
