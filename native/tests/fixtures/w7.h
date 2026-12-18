// W7 doubles only exchange anchored edits. Full sources must stay in Core.
static int w7(const char *p,int mode) {
    if(strstr(p,"PRIVATE_PADDING")) return 110;
    if(strstr(p,"Design the dependency graph")){
        const char *a=strstr(p,"reverse")?"Frontend":"Backend";
        const char *b=strstr(p,"reverse")?"Backend":"Frontend";
        char plan[512];
        snprintf(plan,sizeof(plan),"{\"tasks\":[{\"id\":\"a\",\"worker\":\"%s\",\"task\":\"first\",\"depends_on\":[],\"writes\":[\"a.js\"]},{\"id\":\"b\",\"worker\":\"%s\",\"task\":\"second\",\"depends_on\":[],\"writes\":[\"a.js\"]}]}",a,b);
        reply(plan,mode);
        return 0;
    }
    if(strstr(p,"Judge this candidate")){
        if(!strstr(p,"passed count 1") || !strstr(p,"merged_tree") || !strstr(p,"Candidate SHA-256")) return 111;
        reply("{\"verdict\":\"APPROVE\",\"notes\":\"Checked merged edits\"}",mode);
        return 0;
    }
    const char *at=strstr(p,"W5 snapshot ");
    char token[65],out[512];
    if(!at || sscanf(at,"W5 snapshot %64[a-f0-9]",token)!=1) return 112;
    int conflict=strstr(p,"conflict")!=NULL,resolve=strstr(p,"Resolve overlapping edits")!=NULL;
    snprintf(out,sizeof(out),"{\"op\":\"patch\",\"snapshot\":\"%s\",\"summary\":\"done\",\"edits\":[{\"path\":\"a.js\",\"offset\":%d,\"old\":\"0\",\"new\":\"%d\"}]}",
        token,resolve && strstr(p,"outside") ? 17 : mode==0||conflict ? 15 : 17,
        resolve ? (strstr(p,"discard") ? 1 : 3) : mode==0 ? 1 : 2);
    reply(out,mode);
    return 0;
}
