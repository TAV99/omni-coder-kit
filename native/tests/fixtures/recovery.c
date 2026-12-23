// Offline CLI frames for the coordinated recovery lifecycle test.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>

static void reply(const char *json, int codex) {
    fputs(codex==2 ? "{\"event\":\"result\",\"result\":{\"status\":\"SUCCESS\",\"response\":\"" : codex ? "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\""
                : "{\"is_error\":false,\"result\":\"", stdout);
    for (; *json; json++) {
        if (*json == '"' || *json == '\\') putchar('\\');
        putchar(*json);
    }
    puts(codex==2 ? "\"}}" : codex ? "\"}}\n{\"type\":\"turn.completed\"}" : "\"}");
}


// One slow first wave lets a user queue a request before B is dispatched.
static int structural(const char *prompt,const char *exe) {
    const int merge=strstr(prompt,"p13-merge")!=NULL;
    const int mode=strstr(exe,"agy") ? 2 : strstr(exe,"claude") ? 0 : 1;
    #define A "{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"Implement a\",\"writes\":[\"a.js\"],\"depends_on\":[]},"
    #define PAIR(ID) "{\"id\":\"" ID "\",\"worker\":\"Frontend\",\"task\":\"Pair\",\"writes\":[\"b.js\",\"d.js\"],\"depends_on\":[\"a\"]},"
    #define SPLIT "{\"id\":\"b1\",\"worker\":\"Frontend\",\"task\":\"Implement b1\",\"writes\":[\"b.js\"],\"depends_on\":[\"a\"]}," \
                  "{\"id\":\"b2\",\"worker\":\"Frontend\",\"task\":\"Implement b2\",\"writes\":[\"d.js\"],\"depends_on\":[\"b1\"]},"
    #define C(DEP) "{\"id\":\"c\",\"worker\":\"Backend\",\"task\":\"Implement c\",\"writes\":[\"c.js\"],\"depends_on\":[\"" DEP "\"]}"
    if (strstr(prompt,"Design the dependency graph")) {
        reply(merge ? "{\"tasks\":[" A SPLIT C("b2") "]}" : "{\"tasks\":[" A PAIR("b") C("b") "]}",1);
    } else if (strstr(prompt,"Replan the unfinished")) {
        if (!strstr(prompt,"suggest_replan")) return 20;
        reply("{\"changes\":[{\"id\":\"b\",\"worker\":\"Backend\"}],\"suggest_replan\":\"Split the blocked dependency\"}",1);
    } else if (strstr(prompt,"Propose a structural replan")) {
        if (strstr(prompt,"new-file")) reply("{\"requires_new_run\":true,\"reason\":\"New file permission needed\"}",1);
        else if (strstr(prompt,"invalid-plan")) reply("{}",1);
        else if (strstr(prompt,"replace-last"))
            reply("{\"tasks\":[" A SPLIT "{\"id\":\"c2\",\"worker\":\"Backend\",\"task\":\"Implement c\",\"writes\":[\"c.js\"],\"depends_on\":[\"b2\"]}],\"reason\":\"Replace final task\",\"replaced\":{\"c\":[\"c2\"]}}",1);
        else reply(merge ? "{\"tasks\":[" A PAIR("both") C("both") "],\"reason\":\"Combine modules\",\"replaced\":{\"b1\":[\"both\"],\"b2\":[\"both\"]}}"
                         : "{\"tasks\":[" A SPLIT C("b2") "],\"reason\":\"Separate modules\",\"replaced\":{\"b\":[\"b1\",\"b2\"]}}",1);
    #undef A
    #undef C
    #undef PAIR
    #undef SPLIT
    } else if (strstr(prompt,"Judge this candidate")) {
        const char *schema=strstr(prompt,"Use only these tasks");
        if (!schema || !strstr(prompt,"passed count 1")) return 21;
        if (strstr(prompt,"p13-auto-reject")) {
            if (!strstr(schema,"\"id\":\"b\"") || strstr(schema,"\"id\":\"b2\"")) return 22;
            reply("{\"verdict\":\"APPROVE\",\"notes\":\"original checked\"}",1);
        } else if (strstr(prompt,"p13-split") || strstr(prompt,"p13-auto")) {
            if (!strstr(schema,"\"id\":\"b2\"") || strstr(schema,"\"id\":\"b\"")) return 22;
            reply("{\"verdict\":\"APPROVE\",\"notes\":\"split checked\",\"findings\":[{\"id\":\"tip\",\"task_id\":\"b2\",\"severity\":\"suggestion\",\"title\":\"Tip\",\"suggestion\":\"OK\",\"path\":\"d.js\"}]}",1);
        } else {
            if (merge && !strstr(schema,"\"id\":\"both\"")) return 23;
            reply("{\"verdict\":\"APPROVE\",\"notes\":\"checked\"}",1);
        }
    } else if (strstr(prompt,"Implement a")) {
        usleep(950000);
        reply("{\"summary\":\"Done\",\"files\":[{\"path\":\"a.js\",\"content\":\"module.exports=1;\"}]}",mode);
    } else if (strstr(prompt,"Implement b1")) {
        if (strstr(prompt,"p13-restart"))sleep(2);
        reply("{\"summary\":\"Done\",\"files\":[{\"path\":\"b.js\",\"content\":\"module.exports=2;\"}]}",mode);
    } else if (strstr(prompt,"Implement b2")) reply("{\"summary\":\"Done\",\"files\":[{\"path\":\"d.js\",\"content\":\"module.exports=4;\"}]}",mode);
    else if (strstr(prompt,"Implement c")) reply("{\"summary\":\"Done\",\"files\":[{\"path\":\"c.js\",\"content\":\"module.exports=3;\"}]}",mode);
    else if (mode==2 && strstr(prompt,"p13-auto")) puts("{\"event\":\"result\",\"result\":{\"status\":\"FAILED\",\"error\":\"RESOURCE_EXHAUSTED\"}}");
    else reply("{\"summary\":\"Done\",\"files\":[{\"path\":\"b.js\",\"content\":\"module.exports=2;\"},{\"path\":\"d.js\",\"content\":\"module.exports=4;\"}]}",mode);
    return 0;
}

#ifdef P15
#include "p15.h"
#include "w5.h"
#include "w7.h"
#include "w8.h"
#include "check.h"
#include "project_read.h"
#endif

int main(int argc, char **argv) {
#ifdef P15
    track(argv[0]);
    int checked = cli_check(argc, argv);
    if (checked >= 0) return checked;
#endif
    if (argc == 2 && !strcmp(argv[1], "--version")) {
        puts("offline 1.0");
        return 0;
    }
    char prompt[65536];
    size_t n = fread(prompt, 1, sizeof(prompt)-1, stdin);
    prompt[n] = 0;
#ifdef P15
    if (strstr(prompt, "k1-")) return project_read(prompt);
    if (strstr(prompt,"Replan the unfinished") && (strstr(prompt,"w5-timeout") || strstr(prompt,"w5-partial"))) {
        if(!strstr(prompt,strstr(prompt,"w5-partial")?"worker_error":"\"timeout\"")) return 89;
        reply("{\"changes\":[{\"id\":\"b\",\"worker\":\"Backend\"}]}",1);
        return 0;
    }
    if (strstr(prompt, "w8-archive") && (strstr(prompt, "Omni discovery / design") ||
        strstr(prompt, "Design the dependency graph") || strstr(prompt, "W5 snapshot ") ||
        strstr(prompt, "Judge this candidate")))
        return w8_archive(prompt, strstr(argv[0], "agy") ? 2 : strstr(argv[0], "claude") ? 0 : 1);
    if(strstr(prompt,"w5-w7-dep") && strstr(prompt,"Design the dependency graph")){
        reply("{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"first\",\"depends_on\":[],\"writes\":[\"a.js\"]},"
              "{\"id\":\"b\",\"worker\":\"Frontend\",\"task\":\"second\",\"depends_on\":[\"a\"],\"writes\":[\"b.js\"]}]}",1);
        return 0;
    }
    if(strstr(prompt,"w5-w7-before") && strstr(prompt,"W5 call 2")) sleep(2);
    if(strstr(prompt,"w5-w7-hold") || strstr(prompt,"w5-w7-dep")){
        if(strstr(prompt,"Judge this candidate")) sleep(2);
    }
    if(strstr(prompt,"w7-shared") || (strstr(prompt,"w5-w7") && strstr(prompt,"Judge this candidate")))
        return w7(prompt,strstr(argv[0],"agy")?2:strstr(argv[0],"claude")?0:1);
    if (strstr(prompt,"W5 ") || (strstr(prompt,"w5-") && strstr(prompt,"Judge this candidate"))) return w5(prompt,argc,argv);
    // Leave the real scheduler and recovery budgets untouched. The stub fails
    // both replacement attempts, or holds a named call until cancellation.
    if (strstr(prompt,"fail-replacement") && strstr(argv[0],"claude") && strstr(prompt,"BASE_B")) {
        reply("{}",0);
        return 0;
    }
    if ((strstr(prompt,"hold-replan") && strstr(prompt,"Replan the unfinished")) ||
        (strstr(prompt,"hold-review") && strstr(prompt,"Judge this candidate"))) sleep(3);
    if (strstr(prompt,"dual-quota") || strstr(prompt,"dual-mixed"))
        return dual_failure(prompt,argv[0]);
    if (strstr(prompt,"execution-split")) {
        if (strstr(prompt,"Design the dependency graph")) {
            reply("{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"extra\",\"depends_on\":[],\"writes\":[\"c.js\"]},"
                  "{\"id\":\"z\",\"worker\":\"Backend\",\"task\":\"first\",\"depends_on\":[],\"writes\":[\"a.js\"]},"
                  "{\"id\":\"tail\",\"worker\":\"Frontend\",\"task\":\"second\",\"depends_on\":[\"z\"],\"writes\":[\"b.js\"]}]}",1);
        } else if (strstr(prompt,"Judge this candidate")) {
            if (!strstr(prompt,"passed count 1") || !strstr(prompt,"module.exports=3")) return 45;
            reply("{\"verdict\":\"APPROVE\",\"notes\":\"Checked all files\"}",1);
        } else if (strstr(prompt,"\"id\":\"a\"")) {
            reply("{\"summary\":\"extra\",\"files\":[{\"path\":\"c.js\",\"content\":\"module.exports=3;\"}]}",0);
        } else if (strstr(prompt,"\"id\":\"z\"")) {
            reply("{\"summary\":\"first-contract\",\"files\":[{\"path\":\"a.js\",\"content\":\"module.exports=1;\"}]}",0);
        } else if (strstr(prompt,"\"id\":\"tail\"")) {
            if (!strstr(prompt,"first-contract")) return 46;
            reply("{\"summary\":\"second\",\"files\":[{\"path\":\"b.js\",\"content\":\"module.exports=2;\"}]}",0);
        } else return 47;
        return 0;
    }
    if (strstr(prompt,"dialogue-")) {
        const int mode=strstr(argv[0],"agy") ? 2 : strstr(argv[0],"claude") ? 0 : 1;
        if (strstr(prompt,"Clarify worker requirement") || strstr(prompt,"Check Lead quote")) {
            if (strstr(prompt,"BASE_A") || strstr(prompt,"BASE_B")) return 32;
            if (strstr(prompt,"Check Lead quote")) {
                if (mode!=2) return 33;
                reply(strstr(prompt,"dialogue-veto") ? "{\"confirmed\":false}" : "{\"confirmed\":true}",mode);
            } else if (strstr(prompt,"dialogue-both")) reply("{\"escalate\":true}",mode);
            else if (strstr(prompt,"dialogue-invalid")) reply("{\"quote\":\"fabricated requirement\"}",mode);
            else reply("{\"quote\":\"Use one unit\",\"consult\":\"Frontend\"}",mode);
            return 0;
        }
        if (strstr(prompt,"Judge this candidate")) {
            if (!strstr(prompt,"passed count 1") || strstr(prompt,"private-method")) return 34;
            if (strstr(prompt,"lead-journey")) return mode==1 ? scoped_review(prompt) : 63;
            reply("{\"verdict\":\"APPROVE\",\"notes\":\"Sum checked\"}",mode);
            return 0;
        }
        if (strstr(prompt,"dialogue-transfer") && (strstr(prompt,"Design the dependency graph") ||
            strstr(prompt,"If a requirement is genuinely missing") || strstr(prompt,"Clarification data")))
            return transfer_question(prompt,mode);
        if (strstr(prompt,"dialogue-patch") && strstr(prompt,"If a requirement is genuinely missing") && mode==0) {
            if (!strstr(prompt,"anchored edits") || !strstr(prompt,"BASE_A") || strstr(prompt,"BASE_B")) return 65;
            reply("{\"summary\":\"first\",\"edits\":[{\"path\":\"a.js\",\"offset\":0,\"old\":\"// BASE_A\",\"new\":\"module.exports=1;\"}]}",mode);
            return 0;
        }
        if (strstr(prompt,"If a requirement is genuinely missing")) {
            if (mode==2 && !strstr(prompt,"dialogue-both")) {
                reply("{\"summary\":\"second\",\"files\":[{\"path\":\"b.js\",\"content\":\"module.exports=2;\"}]}",mode);
            } else if (strstr(prompt,"dialogue-human")) {
                reply("{\"questions\":[{\"id\":\"method\",\"type\":\"single\",\"label\":\"private-method\",\"required\":true,\"choices\":[{\"id\":\"one\",\"label\":\"One\"},{\"id\":\"two\",\"label\":\"Two\"}]}]}",mode);
            } else reply("{\"questions\":[{\"id\":\"method\",\"type\":\"text\",\"label\":\"private-method\",\"required\":true}]}",mode);
            return 0;
        }
        if (strstr(prompt,"Clarification data")) {
            if (mode==2 && strstr(prompt,"dialogue-both")) {
                // agy wraps the prompt in a JSON message.
                if (!strstr(prompt,"BASE_B") || strstr(prompt,"BASE_A") ||
                    !strstr(prompt,"\\\"text\\\":\\\"Second unit\\\"") || strstr(prompt,"Use one unit")) return 37;
                reply("{\"summary\":\"second\",\"files\":[{\"path\":\"b.js\",\"content\":\"module.exports=2;\"}]}",mode);
                return 0;
            }
            if (strstr(prompt,"Second unit")) return 38;
            if (strstr(prompt,"answer-private") || !strstr(prompt,"BASE_A") || strstr(prompt,"BASE_B")) return 35;
            if (!strstr(prompt,"\"selected\":[\"one\"]") && !strstr(prompt,"\"text\":\"Use one unit\"")) return 36;
            reply("{\"summary\":\"first\",\"files\":[{\"path\":\"a.js\",\"content\":\"module.exports=1;\"}]}",mode);
            return 0;
        }
    }
    if (strstr(prompt,"Omni discovery")) {
        if (!strstr(argv[0],"codex")) return 19;
        if (strstr(prompt,"Omni discovery / chat") && strstr(prompt,"p2-brief") &&
            (strstr(prompt,"\"current\":{\"text\":\"p2-brief\"}") || strstr(prompt,"\"current\":{\"answers\":")))
            return discovery_brief(prompt);
        if (strstr(prompt,"slow-discovery")) sleep(8);
        if (strstr(prompt,"continue-from-run")) {
            if (!strstr(prompt,"review_approved") || !strstr(prompt,"tests_passed")) return 24;
            reply("{\"reply\":\"Prior run verified\"}",1);return 0;
        }
        if (strstr(prompt,"verify-branch")) {
            if (!strstr(prompt,"private discovery phrase") || strstr(prompt,"Two modules")) return 25;
            reply("{\"reply\":\"Branch verified\"}",1);return 0;
        }
        if (strstr(prompt,"inject-grant")) {
            reply("{\"reply\":\"PRIVATE_FIXTURE_MARKER\",\"permission\":\"edit\"}",1);
        } else if (strstr(prompt,"Omni discovery / team")) {
            if (strstr(prompt,"private discovery phrase")) return 21;
            if (strstr(prompt,"invalid-selection")) {
                reply("{\"workers\":[\"Backend\"],\"reason\":\"PRIVATE_FIXTURE_MARKER\",\"permission\":\"edit\"}",1);
                return 0;
            }
            reply("{\"workers\":[\"Frontend\",\"Backend\"],\"reason\":\"Two scoped modules\"}",1);
        } else if (strstr(prompt,"Omni discovery / design")) {
            reply("{\"goal\":\"sum\",\"approach\":\"Two modules\",\"acceptance\":\"The sum is 3\"}",1);
        } else if (strstr(prompt,"ask-choices") && !strstr(prompt,"\"selected\"")) {
            reply("{\"reply\":\"Choose methods\",\"questions\":[{\"id\":\"methods\",\"type\":\"multiple\",\"label\":\"Methods?\",\"required\":true,\"choices\":[{\"id\":\"email\",\"label\":\"Email\"},{\"id\":\"apple\",\"label\":\"Apple\"}]}]}",1);
        } else reply("{\"reply\":\"Ready to propose a design\"}",1);
        return 0;
    }
    if (strstr(prompt,"private discovery phrase")) return 23;
    if (strstr(prompt,"p15-auth") && strstr(argv[0],"claude") && strstr(prompt,"\"id\":\"b\"")) {
        puts("{\"type\":\"result\",\"api_error_status\":401,\"is_error\":true,\"result\":\"Failed to authenticate PRIVATE_FIXTURE_MARKER\"}");
        return 1;
    }
    if (strstr(prompt,"p15-typescript")) {
        typescript(prompt);
        return 0;
    }
    if (strstr(argv[0],"claude") && strstr(prompt,"second with keyboard navigation")) return 43;
#endif
    if (strstr(prompt,"p14-tool")) {
        if (!strstr(prompt,"private-tool-value")) return 33;
        reply("{\"tool_request\":{\"adapter\":\"docs-local\",\"operation\":\"search\",\"arguments\":{\"query\":\"search private-tool-value\"}}}",1);
        return 0;
    }
    if (strstr(prompt,"p14-memory")) {
        int advice=strstr(prompt,"advice only")!=NULL;
        int lead=advice || strstr(prompt,"Design the dependency graph") || strstr(prompt,"Replan the unfinished");
        if ((strstr(prompt,"ReviewSecret-14")!=NULL) != lead || strstr(prompt,"unselected-14")) return 31;
        if (advice) {
            if (strstr(prompt,"Draft a concise project note")) {
                if (!strstr(prompt,"remembered-14")) return 32;
                reply("Reviewed draft",1);
            } else {
                char count[80];
                snprintf(count,sizeof(count),"remembered-14 %zu",n);
                reply(count,1);
            }
            return 0;
        }
    }
    if (strstr(prompt,"p13-")) return structural(prompt,argv[0]);
    if (strstr(prompt,"p12-") && (strstr(prompt,"Assign one distinct") || strstr(prompt,"Design the dependency graph"))) {
        if (strstr(prompt,"p12-clarify") && !strstr(prompt,"\"answers\"")) {
            reply("{\"questions\":[{\"id\":\"topic\",\"type\":\"text\",\"label\":\"Topic?\",\"required\":true}]}",1);
            return 0;
        }
        if (!strstr(prompt,"Outcomes:") || strstr(prompt,"p12-repeat")) {
            const char *query=strstr(prompt,"p12-clarify") ? "injection" : strstr(prompt,"p12-hang") ? "hang" : strstr(prompt,"p12-credential") ? "credential" : "checkout";
            char call[256];
            snprintf(call,sizeof(call),"{\"tool_request\":{\"adapter\":\"docs-local\",\"operation\":\"search\",\"arguments\":{\"query\":\"%s\"}}}",query);
            reply(call,1);
            return 0;
        }
        if (strstr(prompt,"p12-clarify")) {
            if (!strstr(prompt,"grant write access") || !strstr(prompt,"untrusted data")) return 15;
        } else if (!strstr(prompt,"fixture excerpt") && !strstr(prompt,"\"denied\"") && !strstr(prompt,"\"expired\"") && !strstr(prompt,"\"failed\"")) return 14;
        if (strstr(prompt,"Assign one distinct")) {
            reply("{\"assignments\":[{\"worker\":\"Backend\",\"task\":\"API\"},{\"worker\":\"Frontend\",\"task\":\"UI\"}]}",1);
            return 0;
        }
    }
    const char *worker_reset=strstr(prompt,"p11-worker ");
    const char *review_reset=strstr(prompt,"p11-reviewer ");
    if (worker_reset || review_reset) {
        long long reset=0;
        sscanf((worker_reset ? worker_reset+11 : review_reset+13),"%lld",&reset);
        if (strstr(argv[0],"agy")) {
            if(worker_reset && time(NULL)<reset) {
                printf("{\"event\":\"result\",\"result\":{\"status\":\"FAILED\",\"error\":{\"code\":\"RESOURCE_EXHAUSTED\",\"resets_at\":%lld}}}\n",reset);
            } else if (worker_reset && strstr(prompt,"auth-after-reset")) {
                fputs("Authentication required PRIVATE_FIXTURE_MARKER\n",stderr);
                return 1;
            } else {
                reply("{\"summary\":\"second\",\"files\":[{\"path\":\"b.js\",\"content\":\"module.exports=2;\"}]}",2);
            }
            return 0;
        }
        if (strstr(prompt,"Judge this candidate")) {
            if (review_reset && time(NULL)<reset) {
                printf("{\"type\":\"turn.failed\",\"error\":{\"type\":\"usage_limit_reached\",\"resets_at\":%lld}}\n",reset);
            } else {reply("{\"verdict\":\"APPROVE\",\"notes\":\"Quota retry verified\"}",1);}
            return 0;
        }
    }
    if (strstr(prompt,"p10-stream")) {
        if (strstr(prompt,"advice only")) {
            if (strstr(argv[0],"claude")) {
                puts("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"PRIVATE_REASONING\"}}}");
                printf("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"");
                for(int i=0;i<30;i++) printf("Hello world. ");
                puts("\"}}}");
                fflush(stdout);sleep(2);
                if (strstr(prompt,"fallback-now")) {fputs("usage limit reached PRIVATE_FIXTURE_MARKER",stderr);return 1;}
                printf("{\"type\":\"result\",\"is_error\":false,\"result\":\"");
                for(int i=0;i<30;i++) printf("Hello world. ");
                puts("\"}");
            } else {reply("Fallback answer",1);}
            return 0;
        }
        if (strstr(prompt,"Design the dependency graph")) {
            reply("{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"first\",\"depends_on\":[],\"writes\":[\"a.js\"]},{\"id\":\"b\",\"worker\":\"Frontend\",\"task\":\"second\",\"depends_on\":[],\"writes\":[\"b.js\"]}]}",strstr(argv[0],"codex")!=NULL);return 0;
        }
    }
    if (strstr(prompt,"p10-steer")) {
        if (strstr(prompt,"Propose one replacement instruction")) {
            reply("{\"task\":\"second with keyboard navigation\"}",1);return 0;
        }
        if (strstr(prompt,"Judge this candidate")) {
            if (!strstr(prompt,"passed count 1")) return 12;
            reply("{\"verdict\":\"APPROVE\",\"notes\":\"Verified changed instruction\"}",1);return 0;
        }
        if (strstr(argv[0],"claude") && strstr(prompt,"\"id\":\"a\"")) sleep(2);
        if (strstr(prompt,"Design the dependency graph")) {
            reply("{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"first\",\"depends_on\":[],\"writes\":[\"a.js\"]},{\"id\":\"b\",\"worker\":\"Frontend\",\"task\":\"second\",\"depends_on\":[\"a\"],\"writes\":[\"b.js\"]}]}",1);return 0;
        }
    }
    if (!strstr(prompt, "Omni SDLC") || getenv("OPENAI_API_KEY")) return 2;
    const int multiple = strstr(prompt,"p08-multiple") != NULL;
    if ((multiple || strstr(prompt, "p08-live") || strstr(prompt,"p08-repeat")) && strstr(prompt,"Prior validated answers")) {
        if (!strstr(prompt, "\"answers\"") || strstr(prompt,"p08-repeat")) {
            if (multiple) {
                reply("{\"questions\":[{\"id\":\"methods\",\"type\":\"multiple\",\"label\":\"Methods?\",\"required\":true,\"choices\":[{\"id\":\"email\",\"label\":\"Email\"},{\"id\":\"apple\",\"label\":\"Apple\"},{\"id\":\"phone\",\"label\":\"Phone\"}]}]}",1);
            } else reply("{\"questions\":[{\"id\":\"methods\",\"type\":\"single\",\"label\":\"Method?\",\"required\":true,\"choices\":[{\"id\":\"email\",\"label\":\"Email\"},{\"id\":\"apple\",\"label\":\"Apple\"}]}]}",1);
            return 0;
        }
        if (!multiple && !strstr(prompt, "\"selected\":[\"email\"]")) return 11;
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
        puts("{\"event\":\"result\",\"result\":{\"status\":\"FAILED\",\"error\":\"RESOURCE_EXHAUSTED PRIVATE_FIXTURE_MARKER\"}}");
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
        if ((!strstr(prompt, "quota") && !strstr(prompt, "fail-replacement")) || strstr(prompt, "PRIVATE")) return 5;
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
#ifdef P15
        // Only a scoped reviewer can read the unchanged test alongside both merged files.
        if (strstr(prompt, "require('node:test')")) {
            return scoped_review(prompt);
        }
#endif
        reply("{\"verdict\":\"APPROVE\",\"notes\":\"Sum checked\"}", 1);
    } else {
        reply("{\"tasks\":[{\"id\":\"a\",\"worker\":\"Backend\",\"task\":\"first\",\"depends_on\":[],\"writes\":[\"a.js\"]},"
              "{\"id\":\"b\",\"worker\":\"Frontend\",\"task\":\"second\",\"depends_on\":[],\"writes\":[\"b.js\"]}]}", 1);
    }
    return 0;
}
