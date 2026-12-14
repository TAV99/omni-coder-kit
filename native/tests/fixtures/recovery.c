// Offline CLI frames for the coordinated recovery lifecycle test.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void reply(const char *json, int codex) {
    fputs(codex ? "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\""
                : "{\"is_error\":false,\"result\":\"", stdout);
    for (; *json; json++) {
        if (*json == '"' || *json == '\\') putchar('\\');
        putchar(*json);
    }
    puts(codex ? "\"}}\n{\"type\":\"turn.completed\"}" : "\"}");
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--version")) {
        puts("offline 1.0");
        return 0;
    }
    char prompt[65536];
    size_t n = fread(prompt, 1, sizeof(prompt)-1, stdin);
    prompt[n] = 0;
    if (!strstr(prompt, "Omni SDLC") || getenv("OPENAI_API_KEY")) return 2;
    if ((strstr(prompt, "p08-live") || strstr(prompt,"p08-repeat")) && strstr(prompt,"Prior validated answers")) {
        if (!strstr(prompt, "\"answers\"") || strstr(prompt,"p08-repeat")) {
            reply("{\"questions\":[{\"id\":\"methods\",\"type\":\"single\",\"label\":\"Method?\",\"required\":true,\"choices\":[{\"id\":\"email\",\"label\":\"Email\"},{\"id\":\"apple\",\"label\":\"Apple\"}]}]}",1);
            return 0;
        }
        if (!strstr(prompt, "\"selected\":[\"email\"]")) return 11;
        if (strstr(prompt, "Assign one distinct")) {
            reply("{\"assignments\":[{\"worker\":\"Backend\",\"task\":\"API\"},{\"worker\":\"Frontend\",\"task\":\"UI\"}]}",1);
            return 0;
        }
    }
    if (strstr(prompt, "key-never-forward")) return 8;
    if (strstr(prompt, "remember-lotus") || strstr(prompt, "recall-it") || strstr(prompt, "bad-answer")) {
        if (!strstr(argv[0], "codex") || !strstr(prompt, "advice only") || !strstr(prompt, "Frontend")) return 9;
        if (strstr(prompt, "recall-it")) {
            if (!strstr(prompt, "remember-lotus") || !strstr(prompt, "blue-42") || strstr(prompt, "bad-answer")) return 10;
            reply("remembered-blue-42", 1);
        } else if (strstr(prompt, "bad-answer")) {
            reply("password=private", 1);
        } else {
            reply("blue-42", 1);
        }
        return 0;
    }
    if (strstr(argv[0], "agy")) {
        puts("{\"event\":\"result\",\"result\":{\"status\":\"FAILED\",\"error\":\"RESOURCE_EXHAUSTED PRIVATE\"}}");
    } else if (strstr(argv[0], "claude")) {
        if (strstr(prompt, "reviewer-login") && strstr(prompt, "Judge this candidate")) {
            puts("{\"is_error\":true,\"result\":\"Not logged in PRIVATE\"}");
            return 1;
        }
        if (strstr(prompt, "\"id\":\"a\"")) {
            if (strstr(prompt, "BASE_B")) return 3;
            reply("{\"summary\":\"first\",\"files\":[{\"path\":\"a.js\",\"content\":\"module.exports=1;\"}]}", 0);
        } else {
            if (!strstr(prompt, "BASE_B") || strstr(prompt, "BASE_A")) return 4;
            reply("{\"summary\":\"second\",\"files\":[{\"path\":\"b.js\",\"content\":\"module.exports=2;\"}]}", 0);
        }
    } else if (strstr(prompt, "Replan the unfinished")) {
        if (!strstr(prompt, "quota") || strstr(prompt, "PRIVATE")) return 5;
        reply("{\"changes\":[{\"id\":\"b\",\"worker\":\"Backend\",\"depends_on\":[\"a\"]}]}", 1);
    } else if (strstr(prompt, "Select the tasks to correct")) {
        if (!strstr(prompt,"Please verify")) return 7;
        reply("{\"redo\":[\"b\"]}",1);
    } else if (strstr(prompt, "Judge this candidate")) {
        if (strstr(prompt,"manual-check") && !strstr(prompt,"Please verify")) {
            reply("{\"verdict\":\"NEEDS_FIX\",\"notes\":\"Check b\",\"findings\":[{\"id\":\"F1\",\"task_id\":\"b\",\"severity\":\"must_fix\",\"title\":\"Check b\",\"suggestion\":\"Verify value\",\"path\":\"b.js\",\"line\":1}]}",1);
            return 0;
        }
        if (!strstr(prompt, "passed count 1") || !strstr(prompt, "\"b\":\"Backend\"")) return 6;
        reply("{\"verdict\":\"APPROVE\",\"notes\":\"Sum checked\"}", 1);
    } else {
        reply("{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"first\",\"depends_on\":[],\"writes\":[\"a.js\"]},"
              "{\"id\":\"b\",\"worker\":\"Frontend\",\"task\":\"second\",\"depends_on\":[],\"writes\":[\"b.js\"]}]}", 1);
    }
    return 0;
}
