// W5 speaks JSON over the normal CLI text channel. Only the Core executes operations.
static int w5(const char *prompt,int argc,char **argv) {
    int mode=strstr(argv[0],"agy") ? 2 : strstr(argv[0],"claude") ? 0 : 1;
    if(strstr(prompt,"Judge this candidate")) {
        if(!strstr(prompt,"passed count 1")) return 81;
        reply("{\"verdict\":\"APPROVE\",\"notes\":\"Checked\"}",1);
        return 0;
    }
    int safe=0;
    for(int i=1;i<argc;i++){
        if(mode==0 && !strcmp(argv[i],"--tools") && i+1<argc && !*argv[i+1]) safe=1;
        if(mode==1 && !strcmp(argv[i],"read-only")) safe=1;
        if(mode==2 && strstr(argv[i],"read_url(*)") && strstr(argv[i],"command(*)")) safe=1;
    }
    if(!safe || strstr(prompt,"omni-worker-")) return 82;
    if(strstr(prompt,"W5 handshake")){
        if(strstr(prompt,"BASE_") || strstr(prompt,".js") || strstr(prompt,"Goal:")) return 83;
        reply("{\"op\":\"list\"}",mode);
        return 0;
    }
    char token[65],out[1024];
    const char *header=strstr(prompt,"W5 snapshot ");
    if(!header || sscanf(header,"W5 snapshot %64[a-f0-9]",token)!=1) return 84;
    int a=strstr(prompt,"a.js")!=NULL;
    if(a==!!strstr(prompt,"b.js") || strstr(prompt,a?"BASE_B":"BASE_A")) return 85;
    // Parity with the legacy p10-steer branch: the release audit cancels or crashes Core while
    // Claude still holds task a.
    if(a && mode==0 && strstr(prompt,"Goal: p10-steer")) sleep(2);
    if(!a && mode==2){
        long long reset=0;
        const char *at=strstr(prompt,"w5-reset-");
        if(at && sscanf(at,"w5-reset-%lld",&reset)==1 && time(NULL)<reset){
            printf("{\"event\":\"result\",\"result\":{\"status\":\"FAILED\",\"error\":{\"code\":\"RESOURCE_EXHAUSTED\",\"resets_at\":%lld}}}\n",reset);
            return 0;
        }
        // Parity with the legacy branch, where agy always reports quota: the release audit's
        // "sum" runs expect Frontend to fail so Backend takes task b.
        if(strstr(prompt,"w5-replace") || strstr(prompt,"Goal: sum\\nTask") || strstr(prompt,"Goal: sum\nTask")){
            puts("{\"event\":\"result\",\"result\":{\"status\":\"FAILED\",\"error\":\"RESOURCE_EXHAUSTED PRIVATE_FIXTURE_MARKER\"}}");
            return 0;
        }
        if(strstr(prompt,"w5-timeout") || strstr(prompt,"w5-cancel")) sleep(8);
    }
    // Two pages, a reread, then the exact anchor for the patch.
    if(strstr(prompt,"-w6")){
        if(!a && strstr(prompt,"w5-replace-w6") &&
           (!strstr(prompt,"Completed prerequisites") || !strstr(prompt,"done"))) return 92;
        int step=0;
        const char *call=strstr(prompt,"W5 call ");
        if(!call || sscanf(call,"W5 call %d",&step)!=1) return 93;
        if(step==3 && !strstr(prompt,"PAGE_ONE_001")) return 94;
        if(step==4 && (!strstr(prompt,"PAGE_TWO_002") ||
             (strstr(prompt,"reread") && strstr(prompt,"PAGE_ONE_001")))) return 95;
        if(a && strstr(prompt,"w5-w6-question")) {
            if(step==4){
                if(!strstr(prompt,"If a requirement is genuinely missing") || !strstr(prompt,"reread")) return 97;
                reply("{\"questions\":[{\"id\":\"method\",\"type\":\"single\",\"label\":\"Which method?\",\"required\":true,\"choices\":[{\"id\":\"one\",\"label\":\"One\"},{\"id\":\"two\",\"label\":\"Two\"}]}]}",mode);
                return 0;
            }
            if(step>=5 && (!strstr(prompt,"Clarification data") ||
                !strstr(prompt,"\"selected\":[\"two\"]"))) return 98;
        } else if(step==5 && !strstr(prompt,"PAGE_ONE_001")) return 96;
        if(step==3 && strstr(prompt,"w5-w6-block")){
            snprintf(out,sizeof(out),"{\"op\":\"read\",\"snapshot\":\"%s\",\"path\":\"%s.js\",\"offset\":12,\"bytes\":6144}",token,a?"a":"b");
            reply(out,mode);
            return 0;
        }
        if(step<6) {
            snprintf(out,sizeof(out),"{\"op\":\"read\",\"snapshot\":\"%s\",\"path\":\"%s.js\",\"offset\":%d,\"bytes\":%d}",
                token,a?"a":"b",step==5?0:step==3?3084:12,step==5?9:3072);
            reply(out,mode);
            return 0;
        }
    }
    if(a && strstr(prompt,"w5-auth")){
        fputs("Authentication required PRIVATE_FIXTURE_MARKER\n",stderr);
        return 1;
    }
    if(!a && mode==1 && strstr(prompt,"w5-partial")){
        puts("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"{}\"}}");
        return 0;
    }
    if(a && strstr(prompt,"w5-ask") && strstr(prompt,"If a requirement is genuinely missing")){
        reply("{\"questions\":[{\"id\":\"method\",\"type\":\"single\",\"label\":\"Which method?\",\"required\":true,\"choices\":[{\"id\":\"one\",\"label\":\"One\"},{\"id\":\"two\",\"label\":\"Two\"}]}]}",mode);
        return 0;
    }
    if(a && strstr(prompt,"w5-ask") && !strstr(prompt,"Clarification data")) return 90;
    if(a && strstr(prompt,"w5-unknown")) reply("{\"op\":\"shell\"}",mode);
    else if(a && strstr(prompt,"w5-network")) reply("{\"op\":\"network\",\"url\":\"https://invalid.test\"}",mode);
    else if(a && strstr(prompt,"w5-duplicate")) reply("{\"op\":\"network\",\"op\":\"list\"}",mode);
    else if(a && strstr(prompt,"w5-raw")) reply("{\"summary\":\"test\",\"files\":[{\"path\":\"a.js\",\"content\":\"module.exports=1;\"}]}",mode);
    else if(a && strstr(prompt,"w5-read-denied")){
        snprintf(out,sizeof(out),"{\"op\":\"read\",\"snapshot\":\"%s\",\"path\":\"b.js\",\"offset\":0,\"bytes\":9}",token);
        reply(out,mode);
    } else if(a && (strstr(prompt,"w5-stale") || strstr(prompt,"w5-bad-anchor"))){
        int stale=strstr(prompt,"w5-stale")!=NULL;
        snprintf(out,sizeof(out),"{\"op\":\"patch\",\"snapshot\":\"%s\",\"summary\":\"test\",\"edits\":[{\"path\":\"a.js\",\"offset\":0,\"old\":\"%s\",\"new\":\"module.exports=1;\"}]}",stale?"stale":token,stale?"// BASE_A":"wrong");
        reply(out,mode);
    } else if(strstr(prompt,"W5 call 2")){
        if(strstr(prompt,"BASE_")) return 86;
        snprintf(out,sizeof(out),"{\"op\":\"search\",\"snapshot\":\"%s\",\"query\":\"BASE\"}",token);
        reply(out,mode);
    } else if(strstr(prompt,"W5 call 3")){
        if(strstr(prompt,"BASE_")) return 87;
        if(!(a && strstr(prompt,"w5-ask")) &&
            !strstr(prompt,mode==2?"\\\"matches\\\":[{":"\"matches\":[{")) return 91;
        snprintf(out,sizeof(out),"{\"op\":\"read\",\"snapshot\":\"%s\",\"path\":\"%s.js\",\"offset\":0,\"bytes\":9}",token,a?"a":"b");
        reply(out,mode);
    } else {
        if(!strstr(prompt,a?"// BASE_A":"// BASE_B")) return 88;
        snprintf(out,sizeof(out),"{\"op\":\"patch\",\"snapshot\":\"%s\",\"summary\":\"done\",\"edits\":[{\"path\":\"%s.js\",\"offset\":0,\"old\":\"// BASE_%s\",\"new\":\"module.exports=%d;\"}]}",token,a?"a":"b",a?"A":"B",a?1:2);
        reply(out,mode);
    }
    return 0;
}
