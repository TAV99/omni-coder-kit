import Foundation
import Testing
@testable import OmniCore

/// K3b: one conversation with any CLI, long answers and a team, against the real Core and scripted CLIs.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMNI_CONTRACT_NATIVE"] != nil))
struct RustConversationOptionsTests {
    /// Speaks as whichever CLI it is installed as. A marker in the person's newest message picks the answer.
    private static let cli = #"""
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <unistd.h>
    static char input[1<<20], current[1<<16];
    static const char *me;
    static void quoted(const char *s) {
        putchar('"');
        for (; *s; s++) {
            if (*s=='"' || *s=='\\') { putchar('\\'); putchar(*s); }
            else if (*s=='\n') fputs("\\n",stdout);
            else putchar(*s);
        }
        putchar('"');
    }
    static void answer(const char *raw) {
        if (strstr(me,"codex")) {
            fputs("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":",stdout); quoted(raw); puts("}}");
            puts("{\"type\":\"turn.completed\"}");
        } else if (strstr(me,"agy")) {
            fputs("{\"event\":\"result\",\"result\":{\"status\":\"SUCCESS\",\"response\":",stdout); quoted(raw); puts("}}");
        } else { fputs("{\"type\":\"result\",\"is_error\":false,\"result\":",stdout); quoted(raw); puts("}"); }
        fflush(stdout);
    }
    static void delta(const char *raw) {
        fputs("{\"type\":\"stream_event\",\"event\":{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":",stdout);
        quoted(raw); puts("}}}"); fflush(stdout);
    }
    int main(int argc, char **argv) {
        (void)argc; me=argv[0];
        size_t n=fread(input,1,sizeof input-1,stdin); input[n]=0;
        // agy gets the prompt inside one more JSON string: drop that layer's backslashes.
        size_t kept=0; for (size_t i=0;i<n;i++) if (input[i]!='\\') input[kept++]=input[i];
        input[kept]=0;
        const char *from=strstr(input,"\"current\":"), *to=from?strstr(from,"\"design\":"):0;
        if (from) { size_t len=to?(size_t)(to-from):strlen(from); if(len>=sizeof current) len=sizeof current-1; memcpy(current,from,len); }
        if (strstr(input,"Draft the shared design")) {
            answer("{\"goal\":\"Sum\",\"approach\":\"Two modules\",\"acceptance\":\"Three\"}"); return 0;
        }
        if (strstr(current,"t-fail")) return 17;
        if (strstr(current,"t-partial")) { answer("{\"reply\":\"This answer stops in the mid"); return 0; }
        if (strstr(current,"t-masked")) { answer("{\"reply\":\"Set this:\\n\\npassword=hunter2hunter2\\nDB_HOST=localhost\\n\\nthen start.\"}"); return 0; }
        if (strstr(current,"t-refused")) { answer("{\"reply\":\"-----BEGIN PRIVATE KEY-----\"}"); return 0; }
        if (strstr(current,"t-plain")) { answer("Just words, no envelope."); return 0; }
        if (strstr(current,"t-long")) {
            size_t size=100*1024; char *raw=calloc(size+64,1); strcpy(raw,"{\"reply\":\"");
            for (size_t i=0;i<size;i++) raw[10+i]=i%64==63?'.':(i%8==7?' ':'a');
            strcat(raw,"\"}"); size_t total=strlen(raw);
            for (size_t at=0;at<total;at+=10240) { char piece[10241]; strncpy(piece,raw+at,10240); piece[10240]=0; delta(piece); usleep(60000); }
            usleep(400000); answer(raw); return 0;
        }
        char reply[256]; const char *name=strrchr(me,'/');
        snprintf(reply,sizeof reply,"{\"reply\":\"from %s\"}",name?name+1:me);
        answer(reply); return 0;
    }
    """#

    @MainActor private func open(_ f: P15Fixture, provider: Runtime = .claude) async throws -> DiscoverySession {
        let source = f.home.appendingPathComponent("talk.c"), bin = f.home.appendingPathComponent(".local/bin")
        try Data(Self.cli.utf8).write(to: source)
        let names = ["codex", "claude", "agy"].map(bin.appendingPathComponent)
        for name in names { try FileManager.default.removeItem(at: name) }
        try P15Fixture.run("/usr/bin/cc", ["-w", source.path, "-o", names[0].path])
        for name in names.dropFirst() { try FileManager.default.linkItem(at: names[0], to: name) }
        let client = try await f.launch()
        try #require(client.supportsDirectChat && client.supportsLeadChange)
        let resolved = try #require(realpath(f.project.path, nil))
        defer { free(resolved) }
        let session = DiscoverySession(client: client, project: String(cString: resolved))
        session.selectedProvider = provider
        return session
    }

    @MainActor private func say(_ session: DiscoverySession, _ text: String) async throws -> CoreIPC.DiscoveryEntry {
        session.draft = text
        let sent = session.threadID == nil ? await session.startConversation() : await session.send()
        try #require(sent, "\(session.problem ?? "refused")")
        _ = try await session.waitUntilSettled()
        return try #require(session.talk.last)
    }

    @Test @MainActor func oneConversationMovesBetweenCLIs() async throws {
        let f = try P15Fixture()
        let session = try await open(f)
        #expect(try await say(session, "t-one").reply == "from claude")
        session.pick(.init(provider: .codex, model: ""))
        #expect(session.bringsInAnotherCLI && session.nextLead.provider == .codex)
        let second = try await say(session, "t-two")
        #expect(second.reply == "from codex" && second.writer?.provider == .codex)
        #expect(session.snapshot?.provider == .codex && session.pickedLead == nil && !session.bringsInAnotherCLI)
        // A first turn that fails leaves the conversation where it was. The choice stays for another try.
        session.pick(.init(provider: .agy, model: ""))
        let failed = try await say(session, "t-fail")
        #expect(failed.state == "failed" && failed.writer?.provider == .agy)
        #expect(session.snapshot?.provider == .codex && session.nextLead.provider == .agy)
        session.pick(.init(provider: .codex, model: ""))
        #expect(session.pickedLead == nil)
        #expect(session.talk.compactMap(\.writer?.provider) == [.claude, .codex, .agy])
        await f.stop()
    }

    @Test @MainActor func answersAreKeptWithWhatHappenedToThem() async throws {
        let f = try P15Fixture()
        let session = try await open(f)
        let partial = try await say(session, "t-partial")
        #expect(partial.state == "done" && partial.isPartial && partial.reply?.hasPrefix("This answer stops") == true)
        let plain = try await say(session, "t-plain")
        #expect(plain.reply == "Just words, no envelope." && !plain.isPartial)
        let masked = try await say(session, "t-masked")
        #expect(masked.maskedBlocks == 1 && masked.reply?.contains("hunter2") == false && masked.reply?.contains("DB_HOST") == false
            && masked.reply?.hasSuffix("then start.") == true)
        let refused = try await say(session, "t-refused")
        #expect(refused.state == "failed" && refused.failureReason == "credential_refused")
        await f.stop()
    }

    @Test @MainActor func aLongAnswerShowsToItsEndWhileItIsWritten() async throws {
        let f = try P15Fixture()
        let session = try await open(f)
        session.draft = "t-long"
        #expect(await session.startConversation())
        var shown = 0
        let deadline = ContinuousClock.now + .seconds(20)
        while session.isPending, ContinuousClock.now < deadline {
            shown = max(shown, session.live?.text.utf8.count ?? 0)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(shown > 64 * 1024, "only \(shown) bytes were shown")
        #expect(session.talk.last?.reply?.utf8.count == 100 * 1024)
        await f.stop()
    }

    @Test @MainActor func aQuestionAboutTheDraftKeepsIt() async throws {
        let f = try P15Fixture()
        let session = try await open(f)
        _ = try await say(session, "t-one")
        #expect(await session.proposeDesign())
        _ = try await session.waitUntilSettled()
        let design = try #require(session.snapshot?.design)
        #expect(await session.decideDesign(digest: design.digest, decision: .approve))
        _ = try await say(session, "t-two")
        #expect(session.snapshot?.design == design && session.snapshot?.approved == false)
        await f.stop()
    }

    // MARK: Teams, the note and reading (second order)

    @Test @MainActor func aFirstMessageGoesStraightToATeamLedByThisCLI() async throws {
        let f = try P15Fixture()
        let session = try await open(f)
        try #require(session.offersDestination)
        let client = session.client
        // The saved team is led by Codex. The conversation is with Claude.
        try await client.saveTeam("Đội", team: f.team)
        session.destination = .team
        session.draft = "Làm module tính tổng"
        #expect(await session.startConversation())
        #expect(session.destination == .team && session.draft.isEmpty)
        _ = try await session.waitUntilSettled()
        let design = CoreIPC.DesignProposal(from: try #require(session.snapshot?.design))
        #expect(session.talk.last?.op == "design_propose" && session.talk.last?.inputText == "Làm module tính tổng")

        let lead = try #require(session.snapshot?.leadRequirement)
        func order(_ choice: CoreIPC.TeamLead) -> CoreIPC.HandoverOrder {
            .init(design: design, preset: "Đội", team: choice == .conversation ? f.team.led(by: lead) : f.team,
                  workers: ["Backend", "Frontend"], test: "test.js", teamLead: choice)
        }
        let run = await session.handOver(order(.conversation))
        #expect(run != nil, "\(session.problem ?? "no reason")")
        #expect(session.destination == .chat)
        #expect(session.snapshot?.assembly?.team.first { $0.role == .lead }?.provider == .claude)
        #expect(try await client.team("Đội").first { $0.role == .lead }?.provider == .codex)
        if let run { try await f.cancel(client, run) }
        await f.stop()
    }

    @Test @MainActor func thePersonsNoteIsKeptAndRemoved() async throws {
        let f = try P15Fixture()
        let session = try await open(f)
        try #require(session.supportsThreadNote)
        _ = try await say(session, "t-one")
        #expect(session.snapshot?.nextContext?.note == nil && session.snapshot?.nextContext?.dropped == false)
        #expect(await session.saveNote("Chỉ dùng JavaScript."))
        #expect(session.snapshot?.nextContext?.note?.text == "Chỉ dùng JavaScript." && session.snapshot?.nextContext?.note?.edited == true)
        // The note is not part of the talk.
        #expect(session.talk.count == 1)
        session.pick(.init(provider: .codex, model: ""))
        _ = try await say(session, "t-two")
        #expect(session.snapshot?.nextContext?.note?.text == "Chỉ dùng JavaScript.")
        #expect(await session.saveNote(""))
        #expect(session.snapshot?.nextContext?.note == nil)
        await f.stop()
    }

    @Test @MainActor func oneReadingAnswerHoldsForEveryCLIAndProject() async throws {
        let f = try P15Fixture()
        let folder = try #require(realpath(try f.secondProject().path, nil))
        defer { free(folder) }
        let other = String(cString: folder)
        let session = try await open(f)
        try #require(session.supportsReadScopes)
        #expect(await session.needsReadAnswer())
        #expect(await session.setProjectRead(true))
        for provider in Runtime.allCases {
            session.pick(.init(provider: provider, model: ""))
            #expect(await !session.needsReadAnswer())
        }
        let second = DiscoverySession(client: session.client, project: other)
        #expect(await second.needsReadAnswer())
        #expect(await session.setProjectRead(true, everywhere: true))
        await second.loadProjectRead()
        #expect(await !second.needsReadAnswer())
        #expect(second.projectRead?.scope == "all" && second.projectRead?.allowed == true)
        // This project's own "no" wins over the answer for all.
        #expect(await second.setProjectRead(false))
        #expect(second.projectRead?.allowed == false && second.projectRead?.scope == "project")
        #expect(second.projectRead?.all?.allowed == true)
        #expect(await !second.needsReadAnswer())
        await f.stop()
    }
}
