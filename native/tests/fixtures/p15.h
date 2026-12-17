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

// The reviewer needs the unchanged test as well as the two merged changes.
static int scoped_review(const char *prompt) {
    if (!strstr(prompt, "require('node:test')")) return 64;
    if (!strstr(prompt, "\"merged_files\":{") ||
        !strstr(prompt, "\"a.js\":\"module.exports=1;\"") ||
        !strstr(prompt, "\"b.js\":\"module.exports=2;\"") ||
        !strstr(prompt, "-// BASE_A") || !strstr(prompt, "-// BASE_B")) return 48;
    reply("{\"verdict\":\"APPROVE\",\"notes\":\"Checked both merged files\"}", 1);
    return 0;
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

// Two CLIs fail before the slow sibling finishes its first and only turn.
static int dual_failure(const char *prompt, const char *exe) {
    if (strstr(exe,"agy")) {
        puts("{\"event\":\"result\",\"result\":{\"status\":\"FAILED\",\"error\":\"RESOURCE_EXHAUSTED\"}}");
    } else if (strstr(exe,"codex")) {
        if (strstr(prompt,"dual-quota"))
            puts("{\"type\":\"turn.failed\",\"error\":{\"type\":\"usage_limit_reached\"}}");
        else reply("{}",1);
    } else if (strstr(prompt,"Design the dependency graph")) {
        const char *extra = strstr(prompt,"quad") ?
            ",{\"id\":\"d\",\"worker\":\"Docs\",\"task\":\"fourth\",\"depends_on\":[],\"writes\":[\"d.js\"]}" : "";
        char plan[768];
        snprintf(plan,sizeof(plan),"{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"first\",\"depends_on\":[],\"writes\":[\"a.js\"]},"
              "{\"id\":\"b\",\"worker\":\"Frontend\",\"task\":\"second\",\"depends_on\":[],\"writes\":[\"b.js\"]},"
              "{\"id\":\"api_route\",\"worker\":\"Data\",\"task\":\"third\",\"depends_on\":[],\"writes\":[\"c.js\"]}%s]}",extra);
        reply(plan,0);
    } else if (strstr(prompt,"Replan the unfinished")) {
        if (!strstr(prompt,"\"b\":\"quota\"") ||
            !strstr(prompt,strstr(prompt,"dual-quota") ? "\"api_route\":\"quota\"" : "\"api_route\":\"invalid_output\"")) return 51;
        // Plausible but invalid Lead decisions must fall back to scoped human choices.
        if (strstr(prompt,"edit-done"))
            reply("{\"changes\":[{\"id\":\"a\",\"worker\":\"Backend\"},{\"id\":\"b\",\"worker\":\"Backend\"},{\"id\":\"api_route\",\"worker\":\"Backend\"}]}",0);
        else if (strstr(prompt,"omit-failure"))
            reply("{\"changes\":[{\"id\":\"b\",\"worker\":\"Backend\"}]}",0);
        else if (strstr(prompt,"dependency-cycle"))
            reply("{\"changes\":[{\"id\":\"b\",\"worker\":\"Backend\",\"depends_on\":[\"api_route\"]},{\"id\":\"api_route\",\"worker\":\"Backend\",\"depends_on\":[\"b\"]}]}",0);
        else if (strstr(prompt,"grant-change"))
            reply("{\"changes\":[{\"id\":\"b\",\"worker\":\"Backend\",\"writes\":[\"a.js\"]},{\"id\":\"api_route\",\"worker\":\"Backend\"}]}",0);
        else if (strstr(prompt,"unapproved-split"))
            reply("{\"changes\":[{\"id\":\"b\",\"worker\":\"Backend\"},{\"id\":\"api_route\",\"worker\":\"Backend\"}],\"suggest_replan\":\"Split work\"}",0);
        else reply("{\"changes\":[{\"id\":\"b\",\"worker\":\"Backend\",\"depends_on\":[\"a\"]},"
              "{\"id\":\"api_route\",\"worker\":\"Backend\",\"depends_on\":[\"a\"]}]}",0);
    } else if (strstr(prompt,"Judge this candidate")) {
        if (strstr(prompt,"quad") && !strstr(prompt,"module.exports=4")) return 54;
        if (!strstr(prompt,"passed count 1") || !strstr(prompt,"module.exports=3")) return 52;
        reply("{\"verdict\":\"APPROVE\",\"notes\":\"Checked all three\"}",0);
    } else if (strstr(prompt,"quad") && strstr(prompt,"\"id\":\"d\"")) {
        if (!strstr(prompt,"BASE_D") || strstr(prompt,"BASE_A")) return 55;
        if (strstr(prompt,"Clarification data")) {
            if (!strstr(prompt,"\"selected\":[\"one\"]")) return 56;
            reply("{\"summary\":\"fourth\",\"files\":[{\"path\":\"d.js\",\"content\":\"module.exports=4;\"}]}",0);
        } else {
            reply("{\"questions\":[{\"id\":\"method\",\"type\":\"single\",\"label\":\"Which unit?\",\"required\":true,\"choices\":[{\"id\":\"one\",\"label\":\"One\"},{\"id\":\"two\",\"label\":\"Two\"}]}]}",0);
        }
    } else if (strstr(prompt,"\"id\":\"b\"")) {
        reply("{\"summary\":\"second\",\"files\":[{\"path\":\"b.js\",\"content\":\"module.exports=2;\"}]}",0);
    } else if (strstr(prompt,"\"id\":\"api_route\"")) {
        reply("{\"summary\":\"third\",\"files\":[{\"path\":\"c.js\",\"content\":\"module.exports=3;\"}]}",0);
    } else if (strstr(prompt,"\"id\":\"a\"")) {
        usleep(350000);
        reply("{\"summary\":\"first\",\"files\":[{\"path\":\"a.js\",\"content\":\"module.exports=1;\"}]}",0);
    } else return 53;
    return 0;
}

// P2 chat only. Match the current input so earlier turns cannot trigger another failure.
static int discovery_brief(const char *prompt) {
    if (strstr(prompt,"\"current\":{\"text\":")) {
        reply("{\"reply\":\"Clarify the goal\",\"questions\":["
              "{\"id\":\"goal\",\"type\":\"text\",\"label\":\"Goal?\",\"required\":true},"
              "{\"id\":\"target\",\"type\":\"single\",\"label\":\"Target?\",\"required\":true,"
              "\"choices\":[{\"id\":\"mac\",\"label\":\"Mac\",\"recommended\":true},{\"id\":\"web\",\"label\":\"Web\"}]},"
              "{\"id\":\"extras\",\"type\":\"multiple\",\"label\":\"Extras?\",\"required\":false,\"allow_other\":true,"
              "\"choices\":[{\"id\":\"docs\",\"label\":\"Docs\"},{\"id\":\"tests\",\"label\":\"Tests\"}]}]}",1);
    } else if (strstr(prompt,"\"current\":{\"answers\":[{\"id\":\"goal\",\"text\":\"p2-quota\"}")) {
        puts("{\"type\":\"turn.failed\",\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"PRIVATE_FIXTURE_MARKER\"}}");
    } else if (strstr(prompt,"\"current\":{\"answers\":[{\"id\":\"goal\",\"text\":\"p2-auth\"}")) {
        fputs("Authentication required PRIVATE_FIXTURE_MARKER\n",stderr);
        return 1;
    } else {
        reply("{\"reply\":\"Ready to propose a design\"}",1);
    }
    return 0;
}

// The completed sibling must survive a handoff of api_route to its authorized fallback.
static int transfer_question(const char *prompt, int mode) {
    if (strstr(prompt,"Design the dependency graph")) {
        reply("{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"first\",\"depends_on\":[],\"writes\":[\"a.js\"]},"
              "{\"id\":\"api_route\",\"worker\":\"Frontend\",\"task\":\"second\",\"depends_on\":[\"a\"],\"writes\":[\"b.js\"]}]}",mode);
    } else if (!strstr(prompt,"api_route")) {
        if (mode!=0 || !strstr(prompt,"BASE_A")) return 61;
        reply("{\"summary\":\"first\",\"files\":[{\"path\":\"a.js\",\"content\":\"module.exports=1;\"}]}",mode);
    } else if (strstr(prompt,"Clarification data")) {
        if (mode!=0 || !strstr(prompt,"BASE_B") || strstr(prompt,"BASE_A") ||
            !strstr(prompt,"\"selected\":[\"one\"]") || strstr(prompt,"answer-route")) return 62;
        reply("{\"summary\":\"second\",\"files\":[{\"path\":\"b.js\",\"content\":\"module.exports=2;\"}]}",mode);
    } else {
        reply("{\"questions\":[{\"id\":\"method\",\"type\":\"single\",\"label\":\"private-method\",\"required\":true,"
              "\"choices\":[{\"id\":\"one\",\"label\":\"One\"},{\"id\":\"two\",\"label\":\"Two\"}]}]}",mode);
    }
    return 0;
}
