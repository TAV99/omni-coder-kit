// Only track process identities in the private provider directories.
static void track(const char *exe) {
    const char *config = strstr(exe, "codex") ? ".codex" :
                         strstr(exe, "claude") ? ".claude" : ".gemini";
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s/pids", getenv("HOME"), config);
    FILE *log = fopen(path, "a");
    if (!log) exit(40);
    fprintf(log,"%d\n",getpid());
    if (fclose(log)) exit(41);
}

static void typescript(const char *prompt) {
    if (strstr(prompt,"Assign one distinct")) {
        reply("{\"assignments\":[{\"worker\":\"Developer\",\"task\":\"pricing\"}]}",1);
    } else if (strstr(prompt,"Judge this candidate")) {
        if (!strstr(prompt,"passed count 3")) exit(42);
        reply("{\"verdict\":\"APPROVE\",\"notes\":\"Checked pricing\"}",1);
    } else {
        reply("{\"files\":["
              "{\"path\":\"src/index.ts\",\"content\":\"export {subtotal,total} from './pricing.js'\"},"
              "{\"path\":\"src/pricing.ts\",\"content\":\"import {applyDiscount} from './pricing/discount.js';export const subtotal=(unit:number,count:number)=>unit*count;export const total=(unit:number,count:number)=>applyDiscount(subtotal(unit,count),count)\"},"
              "{\"path\":\"src/pricing/discount.ts\",\"content\":\"export const applyDiscount=(subtotal:number,count:number)=>count>=10?subtotal-Math.floor(subtotal/10):subtotal\"}]}",2);
    }
}
