// Reuse the established protocol encoders and structural double, never a real CLI.
#define P15
#define main recovery_main
#include "recovery.c"
#undef main

static int reviews(void) {
    char path[4096];
    snprintf(path,sizeof(path),"%s/.codex/autonomy-reviews",getenv("HOME"));
    int n=0;
    FILE *f=fopen(path,"r");
    if(f) { fscanf(f,"%d",&n); fclose(f); }
    f=fopen(path,"w");
    if(!f) return -1;
    fprintf(f,"%d",n+1); fclose(f);
    return n;
}
int main(int argc,char **argv) {
    track(argv[0]);
    int checked=cli_check(argc,argv);
    if(checked>=0) return checked;
    if(argc==2 && !strcmp(argv[1],"--version")) { puts("offline 1.0"); return 0; }
    char prompt[262144];
    size_t n=fread(prompt,1,sizeof(prompt)-1,stdin); prompt[n]=0;
    int mode=strstr(argv[0],"agy")?2:strstr(argv[0],"claude")?0:1;
    if(strstr(prompt,"Omni discovery / team")) {
        reply("{\"workers\":[\"Frontend\",\"Backend\"],\"reason\":\"Two modules\"}",1); return 0;
    }
    if(strstr(prompt,"Omni discovery / design")) {
        reply("{\"goal\":\"autonomy-once\",\"approach\":\"Two modules\",\"acceptance\":\"The sum is 3\"}",1); return 0;
    }
    if(strstr(prompt,"Omni discovery")) {
        reply("{\"reply\":\"Ready\"}",1); return 0;
    }
    if(strstr(prompt,"p13-auto")) {
        if(strstr(prompt,"Propose a structural replan") && strstr(prompt,"add-path")) {
            reply("{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"Implement a\",\"writes\":[\"a.js\"],\"depends_on\":[]},{\"id\":\"b1\",\"worker\":\"Frontend\",\"task\":\"Implement b1\",\"writes\":[\"b.js\"],\"depends_on\":[\"a\"]},{\"id\":\"b2\",\"worker\":\"Frontend\",\"task\":\"Implement b2\",\"writes\":[\"d.js\",\"e.js\"],\"depends_on\":[\"b1\"]},{\"id\":\"c\",\"worker\":\"Backend\",\"task\":\"Implement c\",\"writes\":[\"c.js\"],\"depends_on\":[\"b2\"]}],\"reason\":\"New write path needs owner permission\",\"replaced\":{\"b\":[\"b1\",\"b2\"]}}",1);
            return 0;
        }
        return structural(prompt,argv[0]);
    }
    if(strstr(prompt,"Design the dependency graph")) {
        const char *third=strstr(prompt,"three")?",{\"id\":\"c\",\"worker\":\"Data\",\"task\":\"third\",\"writes\":[\"c.js\"],\"depends_on\":[]}":"";
        char result[2048];
        snprintf(result,sizeof(result),"{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"first\",\"writes\":[\"a.js\"],\"depends_on\":[]},{\"id\":\"b\",\"worker\":\"Frontend\",\"task\":\"second\",\"writes\":[\"b.js\"],\"depends_on\":[]}%s]}",third);
        reply(result,mode);
    } else if(strstr(prompt,"Select the tasks to correct")) {
        // Deliberately omit b: Core must add every selected finding's target.
        reply("{\"redo\":[\"a\"]}",mode);
    } else if(strstr(prompt,"Judge this candidate")) {
        int round=reviews(); if(round<0) return 92;
        if(round==0 && strstr(prompt,"autonomy-unroutable")) {
            reply("{\"verdict\":\"NEEDS_FIX\",\"notes\":\"Ask for routing\",\"findings\":[{\"id\":\"F1\",\"severity\":\"must_fix\",\"title\":\"Missing task\",\"suggestion\":\"Ask the person\"}]}",mode);
            return 0;
        }
        if(round>0 && !strstr(prompt,"autonomy-always") && !strstr(prompt,"autonomy-mixed")) reply("{\"verdict\":\"APPROVE\",\"notes\":\"Checked\"}",mode);
        else {
            char result[2048];
            const char *severity=strstr(prompt,"autonomy-suggestions")?"suggestion":"must_fix";
            snprintf(result,sizeof(result),"{\"verdict\":\"NEEDS_FIX\",\"notes\":\"Verify both\",\"findings\":[{\"id\":\"F1\",\"task_id\":\"a\",\"severity\":\"%s\",\"title\":\"Verify a\",\"suggestion\":\"Check a\",\"path\":\"a.js\"},{\"id\":\"F2\",\"task_id\":\"b\",\"severity\":\"%s\",\"title\":\"Verify b\",\"suggestion\":\"Check b\",\"path\":\"b.js\"}]}",severity,severity);
            reply(result,mode);
        }
    } else {
        const char *path=strstr(prompt,"third")?"c.js":strstr(prompt,"second")?"b.js":"a.js";
        int value=!strcmp(path,"c.js")?3:!strcmp(path,"b.js")?2:1;
        if(value==1 && strstr(prompt,"human-test-fail")) {
            char marker[4096];
            snprintf(marker,sizeof(marker),"%s/.claude/worker-round",getenv("HOME"));
            int round=0; FILE *f=fopen(marker,"r");
            if(f) { fscanf(f,"%d",&round); fclose(f); }
            f=fopen(marker,"w"); if(!f) return 94;
            fprintf(f,"%d",round+1); fclose(f);
            if(round>=3) value=0;
        }
        if(value==1 && strstr(prompt,"autonomy-mixed")) {
            char marker[4096];
            snprintf(marker,sizeof(marker),"%s/.claude/first-worker",getenv("HOME"));
            FILE *f=fopen(marker,"r");
            if(f) fclose(f);
            else { f=fopen(marker,"w"); if(!f) return 93; fclose(f); value=0; }
        }
        char result[512];
        snprintf(result,sizeof(result),"{\"summary\":\"Checked\",\"files\":[{\"path\":\"%s\",\"content\":\"module.exports=%d;\"}]}",path,value);
        reply(result,mode);
    }
    return 0;
}
