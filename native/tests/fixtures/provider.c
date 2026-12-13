// Offline CLI protocol double. No provider SDK, network, filesystem or shell.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc, char **argv) {
    char prompt[65536];
    size_t n = fread(prompt, 1, sizeof(prompt)-1, stdin);
    prompt[n] = 0;
    if (getenv("OPENAI_API_KEY") || !strstr(prompt, "Omni SDLC")) return 2;
    if (strstr(argv[0], "claude")) {
        if (!strstr(prompt,"SELECTED_SOURCE") || !strstr(prompt, "SELECTED_SKILL")) return 3;
        puts("{\"is_error\":false,\"result\":\"Backend findings\"}");
    } else if (strstr(argv[0],"agy")) {
        if (strstr(prompt,"SELECTED_SOURCE") || strstr(prompt,"SELECTED_SKILL")) return 4;
        puts("{\"event\":\"result\",\"result\":{\"status\":\"SUCCESS\",\"response\":\"Frontend findings\"}}");
    } else {
        if (strstr(prompt,"SELECTED_SOURCE") || strstr(prompt,"SELECTED_SKILL")) return 5;
        if (strstr(prompt, "assignments")) {
            puts("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"{\\\"assignments\\\":[{\\\"worker\\\":\\\"Backend\\\",\\\"task\\\":\\\"API\\\"},{\\\"worker\\\":\\\"Frontend\\\",\\\"task\\\":\\\"UI\\\"}]}\"}}");
        } else {
            if (!strstr(prompt,"Backend findings") || !strstr(prompt,"Frontend findings")) return 6;
            if (strstr(prompt,"MALFORMED")) {
                puts("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"APPROVE\"}}");
            } else {
                puts("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"{\\\"verdict\\\":\\\"APPROVE\\\",\\\"notes\\\":\\\"Reviewed both proposals\\\"}\"}}");
            }
        }
        puts("{\"type\":\"turn.completed\"}");
    }
    return 0;
}
