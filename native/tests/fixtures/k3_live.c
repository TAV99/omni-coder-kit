// Offline discovery stream double. Only reads stdin and its disposable HOME.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
static void pause_ms(int ms) { struct timespec t={ms/1000,(ms%1000)*1000000L}; nanosleep(&t,0); }
static const char *state=".claude"; // Each CLI may write only its own folder.
static void mark(const char *name) {
    char path[4096]; snprintf(path,sizeof path,"%s/%s/%s",getenv("HOME"),state,name);
    char temporary[4200]; snprintf(temporary,sizeof temporary,"%s.%d",path,getpid());
    FILE *f=fopen(temporary,"w"); if(!f) exit(90);
    struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
    fprintf(f,"%d\n%llu\n",getpid(),(unsigned long long)now.tv_sec*1000000000ULL+(unsigned long long)now.tv_nsec); fclose(f); if(rename(temporary,path)) exit(91);
}
static void delta(const char *kind,const char *text) {
    printf("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"%s_delta\",\"%s\":\"%s\"}}}\n",kind,kind,text);
    fflush(stdout);
}
static void result(const char *text) {
    printf("{\"type\":\"result\",\"is_error\":false,\"result\":\"%s\"}\n",text); fflush(stdout);
}
static void json_string(const char *s) {
    putchar('"');
    for (;*s;s++) { if (*s=='"' || *s=='\\') putchar('\\'); putchar(*s); }
    putchar('"');
}
int main(int argc, char **argv) {
    (void)argc;
    if(strstr(argv[0],"codex")) state=".codex"; else if(strstr(argv[0],"agy")) state=".gemini";
    char input[65536]; size_t n=fread(input,1,sizeof input-1,stdin); input[n]=0;
    mark("started");
    const char *large=strstr(input,"k3b-long-");
    if(large) {
        int kib=0, width=0; sscanf(large,"k3b-long-%d-%d",&kib,&width);
        const char *unit=width==1?"a":"Tiếng Việt 😀 ";
        size_t length=(size_t)kib*1024/strlen(unit)*strlen(unit);
        char *raw=calloc(length+32,1); strcpy(raw,"{\"reply\":\"");
        for(size_t i=0;i<length;i+=strlen(unit)) memcpy(raw+10+i,unit,strlen(unit));
        strcpy(raw+10+length,"\"}");
        if(strstr(argv[0],"codex")) {
            fputs("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":",stdout); json_string(raw); puts("}}");
            puts("{\"type\":\"turn.completed\"}");
        } else if(strstr(argv[0],"agy")) {
            fputs("{\"event\":\"result\",\"result\":{\"status\":\"SUCCESS\",\"response\":",stdout); json_string(raw); puts("}}");
        } else { fputs("{\"type\":\"result\",\"is_error\":false,\"result\":",stdout); json_string(raw); puts("}"); }
        fflush(stdout); free(raw); pause_ms(700); return 0;
    }
    if(strstr(input,"k3-run-hold")) { mark("run-active"); pause_ms(4000); return 17; }
    if(strstr(input,"k3-status-")) {
        int status=atoi(strstr(input,"k3-status-")+10);
        delta("text","A conversation about rate limit PRIVATE_PROVIDER_TEXT");
        printf("{\"type\":\"result\",\"is_error\":true,\"api_error_status\":%d,\"result\":\"PRIVATE_PROVIDER_TEXT\"}\n",status);
        return 1;
    }
    if(strstr(input,"k3-crash")) { fputs("PRIVATE_PROVIDER_TEXT\n",stderr); return 17; }
    if(strstr(input,"k3-volume-") || strstr(input,"k3-tool")) {
        int count=strstr(input,"k3-volume-33")?120000:8000;
        // Envelope overhead alone exceeds 2 MiB; deltas total <128 KiB.
        for(int i=0;i<count;i++) {
            fputs("{\"type\":\"stream_event\",\"padding\":\"abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\" \"}}}\n",stdout);
        }
        fflush(stdout);
        if(strstr(input,"k3-tool")) puts("{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"name\":\"shell\"}]}}");
        result("{\\\"reply\\\":\\\"Short final\\\"}");
        if(strstr(input,"k3-volume-33")) pause_ms(2000);
        return 0;
    }
    if(strstr(input,"k3-read") && !strstr(input,"Core read outcomes")) {
        delta("text","{\\\"read\\\":[{\\\"file\\\":\\\"a.rs\\\",\\\"from\\\":1,\\\"lines\\\":1}]}");
        mark("read"); pause_ms(200);
        result("{\\\"read\\\":[{\\\"file\\\":\\\"a.rs\\\",\\\"from\\\":1,\\\"lines\\\":1}]}");
        pause_ms(200); return 0;
    }
    pause_ms(250);
    delta("thinking","K3_EPHEMERAL_THOUGHT working working working working working working working working working working working working working working working working");
    mark("thinking"); pause_ms(250);
    delta("text","{\\\"reply\\\":\\\"Xin chào 😀 this reply has enough harmless padding to release the held back suffix while the CLI is still writing. ");
    mark("answering"); pause_ms(300);
    if(strstr(input,"k3-hold")) pause_ms(4000);
    delta("text","Finished\\\"}");
    result("{\\\"reply\\\":\\\"Xin chào 😀 this reply has enough harmless padding to release the held back suffix while the CLI is still writing. Finished\\\"}");
    mark("complete"); pause_ms(200); // Core must wait for process exit.
    return 0;
}
