import Foundation
import Testing
@testable import OmniCore
@testable import OmniUI

/// The CLI check page: sign-in script, state words, first-launch selection and the sidebar badge.
@Suite struct CLICheckPresentationTests {
    private let decoder = RPC.decoder()

    private func row(_ provider: String, _ state: String, reason: String = "",
                     command: [String] = []) throws -> CoreIPC.CLIStatus {
        let argv = command.map { #""\#($0)""# }.joined(separator: ",")
        let json = #"{"provider":"\#(provider)","state":"\#(state)","version":"1.0","worker_pin_eligible":false,"reason":"\#(reason)","sign_in_command":[\#(argv)]}"#
        return try decoder.decode(CoreIPC.CLIStatus.self, from: Data(json.utf8))
    }

    private func report(_ rows: [CoreIPC.CLIStatus], checked: Bool = true) -> CoreIPC.CLIStatusReport {
        .init(hasChecked: checked, checkedAt: checked ? 1_797_700_000 : nil, rows: rows)
    }

    @Test func signInScriptRunsOnlyCoresFixedCommand() throws {
        let script = try #require(SignInLauncher.script(["claude", "auth", "login"]))
        #expect(script == """
        #!/bin/zsh -l
        'claude' 'auth' 'login'
        echo; echo "Xong thì quay lại Omni và bấm Kiểm tra lại."

        """)
        #expect(SignInLauncher.script([]) == nil)
        #expect(SignInLauncher.script(["codex", "login; rm"]) == nil)
        #expect(SignInLauncher.script(["codex", "Login"]) == nil)
        #expect(SignInLauncher.script(["codex", "--x=$(id)"]) == nil)
        #expect(SignInLauncher.script(["agy", "login"]) != nil)
    }

    @Test func signInFileIsPrivateAndExecutable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try #require(try SignInLauncher.write(["codex", "login"], in: dir))
        #expect(url.pathExtension == "command")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("'codex' 'login'"))
        #expect(try SignInLauncher.write(["codex", "a b"], in: dir) == nil)
    }

    @Test func statesReadPlainly() throws {
        #expect(CLICheckText.state(try row("codex", "ready")) == "Đã sẵn sàng")
        #expect(CLICheckText.state(try row("codex", "signed_out")) == "Chưa đăng nhập")
        #expect(CLICheckText.state(try row("codex", "not_installed")) == "Chưa cài")
        #expect(CLICheckText.state(try row("codex", "unknown", reason: "timeout"))
                == "Không rõ: lệnh kiểm tra không trả lời trong 10 giây")
        #expect(CLICheckText.state(try row("codex", "unknown", reason: "keyring_locked"))
                == "Không rõ: chuỗi khóa (Keychain) đang khóa")
        #expect(CLICheckText.state(try row("codex", "unknown", reason: "new_code")) == "Không rõ (new_code)")
        #expect(CLICheckText.catalogError("timeout") == "Quét model quá 20 giây.")
        #expect(CLICheckText.catalogError("") == nil)
        #expect(CLICheckText.installPage(.claude).absoluteString == "https://code.claude.com/docs/en/setup")
        #expect(CLICheckText.signInGuide(.agy).absoluteString == "https://antigravity.google/docs/install?tab=cli")
    }

    @Test func pageOpensByItselfOnlyBeforeTheFirstCheck() throws {
        #expect(CLICheckText.opensFirst(report([], checked: false)))
        #expect(!CLICheckText.opensFirst(report([try row("codex", "signed_out")])))
        #expect(!CLICheckText.opensFirst(nil))
    }

    @Test func badgeWarnsWhenThePresetOrEveryCLIIsNotReady() throws {
        let mixed = report([try row("codex", "ready"), try row("claude", "signed_out"), try row("agy", "not_installed")])
        #expect(!CLICheckText.needsAttention(mixed, preset: [.codex]))
        #expect(CLICheckText.needsAttention(mixed, preset: [.codex, .claude]))
        #expect(!CLICheckText.needsAttention(mixed, preset: []))
        let none = report([try row("codex", "signed_out"), try row("claude", "unknown")])
        #expect(CLICheckText.needsAttention(none, preset: []))
        #expect(!CLICheckText.needsAttention(report([], checked: false), preset: [.codex]), "nothing checked yet")
        #expect(!CLICheckText.needsAttention(nil, preset: [.codex]))
    }

    @Test func pickerTreatsAnEmptyModelAsTheCLIDefault() {
        #expect(CatalogModelPicker.selection(nil) == nil)
        #expect(CatalogModelPicker.selection("") == nil)
        #expect(CatalogModelPicker.selection("opus") == "opus")
        let single = CoreIPC.ModelOption(id: "m", label: "M", efforts: ["low"], defaultEffort: "low")
        #expect(!CatalogModelPicker.unusable("high", on: nil))
        #expect(!CatalogModelPicker.unusable("", on: single))
        #expect(!CatalogModelPicker.unusable("low", on: single))
        #expect(CatalogModelPicker.unusable("high", on: single), "a saved level the model dropped is shown, not hidden")
    }
}
