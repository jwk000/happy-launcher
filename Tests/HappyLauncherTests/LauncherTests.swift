import AppKit
import XCTest
@testable import HappyLauncher

final class LauncherTests: XCTestCase {
    func command(_ script: String = "true") -> LauncherCommand {
        LauncherCommand(id: "test", name: "Test", script: script)
    }

    func testLegacyConfigurationRoundTrip() throws {
        let data = Data(#"{"commands":[{"id":"old","name":"旧命令","script":"echo ok","workingDirectory":"/tmp","environment":{"FOO":"bar"}}]}"#.utf8)
        let config = try JSONDecoder().decode(LauncherConfig.self, from: data)
        XCTAssertEqual(config.commands[0].resolvedKind, .shell)
        XCTAssertEqual(config.commands[0].environment?["FOO"], "bar")
        let roundTrip = try JSONDecoder().decode(LauncherConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(config.commands, roundTrip.commands)
    }

    func testCardContentUsesTheActualCommandKind() {
        var item = command("echo shell")
        XCTAssertEqual(item.cardContent, "echo shell")
        item.kind = .workflow
        item.steps = [WorkflowStep(name: "准备", script: "pwd"), WorkflowStep(name: "执行", script: "date")]
        XCTAssertEqual(item.cardContent, "# 1. 准备\npwd\n\n# 2. 执行\ndate")
        item.kind = .quicklink
        item.urlTemplate = "https://example.com/{query}"
        XCTAssertEqual(item.cardContent, item.urlTemplate)
    }

    @MainActor func testCommandCardOutputFollowsExecutionAndSurvivesOtherRuns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WorkspaceStore(directory: root)
        let first = command("printf 'first output'")
        let second = LauncherCommand(id: "two", name: "Second", script: #"printf '%s' "$HL_PARAM_query" >&2; exit 7"#,
                                     parameters: [CommandParameter()])
        let model = LauncherViewModel(store: store)
        func waitForExit() async throws {
            for _ in 0..<500 {
                if !model.isRunning { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(model.isRunning)
        }
        model.run(command: first, fromCard: "a")
        XCTAssertTrue(model.outputCardIDs.contains("a"))
        XCTAssertEqual(model.output(for: first.id)?.running, true)
        model.hideOutput(on: "a")
        XCTAssertTrue(model.isRunning)
        try await waitForExit()
        XCTAssertFalse(model.outputCardIDs.contains("a"))
        let log = try XCTUnwrap(model.output(for: first.id)?.text)
        XCTAssertTrue(log.contains("first output"))
        model.showOutput(on: "a")
        model.run(command: second, fromCard: "b")
        model.submitPendingCommand()
        XCTAssertFalse(model.outputCardIDs.contains("b"))
        XCTAssertNil(model.output(for: second.id))
        model.runValues["query"] = "second output"
        model.submitPendingCommand()
        XCTAssertEqual(model.outputCardIDs, ["a", "b"])
        try await waitForExit()
        XCTAssertEqual(model.output(for: first.id)?.text, log)
        let secondOutput = try XCTUnwrap(model.output(for: second.id))
        XCTAssertTrue(secondOutput.text.contains("second output"))
        XCTAssertTrue(secondOutput.status.contains("7"))
        XCTAssertFalse(secondOutput.running)
    }

    func testSearchAliasesDescriptionAndMultipleWords() {
        var first = command()
        first.id = "first"
        first.name = "build project"
        var second = command()
        second.name = "构建工具"
        second.description = "Unity 发布"
        second.aliases = ["build", "bd"]
        XCTAssertEqual(CommandPreparation.search([first, second], query: "BUILD").first?.id, second.id)
        XCTAssertEqual(CommandPreparation.search([first, second], query: "unity 发布"), [second])
        XCTAssertEqual(CommandPreparation.search([first, second], query: "bd"), [second])
        XCTAssertEqual(CommandPreparation.search([first, second], query: "missing"), [])
        XCTAssertEqual(CommandPreparation.search([first, second], query: "  "), [first, second])
    }

    func testParameterValidation() throws {
        var item = command()
        item.parameters = [CommandParameter(name: "branch", label: "分支", type: .choice, options: ["main", "dev"])]
        XCTAssertThrowsError(try CommandPreparation.validate(item, values: [:]))
        XCTAssertThrowsError(try CommandPreparation.validate(item, values: ["branch": "other"]))
        XCTAssertNoThrow(try CommandPreparation.validate(item, values: ["branch": "dev"]))
        let duplicate = item.parameters![0]
        item.parameters?.append(duplicate)
        XCTAssertThrowsError(try CommandPreparation.validate(item, values: ["branch": "dev"]))
        for name in ["1x", "a-b", "input", "file", "files", "$(whoami)"] {
            item.parameters = [CommandParameter(name: name)]
            XCTAssertThrowsError(try CommandPreparation.validate(item, values: [name: "ok"]))
        }
    }

    func testQuicklinkEncodesValuesWithoutChangingQueryStructure() throws {
        let text = "中文 &x=1/#?%+ {query}"
        let url = try CommandPreparation.quicklink("https://example.com/search?q={query}&text={input}&again={query}", values: ["query": text], input: CommandInput(text: "a&b"))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items[0].value, text)
        XCTAssertEqual(items[1].value, "a&b")
        XCTAssertEqual(items[2].value, text)
        for template in ["file:///tmp/{query}", "javascript:alert(1)", "https://example.com/{missing}", "https://", "https://user:pass@example.com"] {
            XCTAssertThrowsError(try CommandPreparation.quicklink(template, values: ["query": "ok"], input: CommandInput()))
        }
    }

    func testShellParametersAreDataAndPreserveContext() async throws {
        let value = "space ' quote \" ; $(printf INJECTED) `printf bad`\n第二行"
        var item = command(#"printf '%s\n%s\n%s' "$HL_PARAM_query" "$HL_INPUT" "$HL_FILE""#)
        item.parameters = [CommandParameter()]
        let result = try await WorkflowRunner.run(command: item, values: ["query": value], input: CommandInput(text: "selected", files: ["/tmp/a b.txt"])) { _ in }
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.output, value + "\nselected\n/tmp/a b.txt")
    }

    func testWorkflowPassesOutputAndStopsOnFailure() async throws {
        var item = command()
        item.kind = .workflow
        item.steps = [
            WorkflowStep(name: "one", script: "printf 'first value'"),
            WorkflowStep(name: "two", script: #"printf '%s-second' "$HL_PREVIOUS_OUTPUT"; exit 7"#),
            WorkflowStep(name: "must not run", script: "printf WRONG")
        ]
        let result = try await WorkflowRunner.run(command: item, values: [:], input: CommandInput()) { _ in }
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertEqual(result.output, "first value-second")
        item.steps = []
        do {
            _ = try await WorkflowRunner.run(command: item, values: [:], input: CommandInput()) { _ in }
            XCTFail("Empty workflow must fail")
        } catch { XCTAssertTrue(error is CommandValidationError) }
    }

    func testWorkingDirectoryAndEnvironmentRemainSupported() async throws {
        var item = command(#"printf '%s|%s' "$PWD" "$CUSTOM_VALUE""#)
        item.workingDirectory = "/private/tmp"
        item.environment = ["CUSTOM_VALUE": "kept"]
        let result = try await ShellRunner.run(command: item)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.output, "/private/tmp|kept")
    }

    @MainActor func testSelectionPasteboardTextAndFiles() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("selected text", forType: .string)
        XCTAssertEqual(SelectionInput.read(pasteboard), CommandInput(text: "selected text"))
        pasteboard.clearContents()
        pasteboard.writeObjects([NSURL(fileURLWithPath: "/tmp/a b.txt"), NSURL(fileURLWithPath: "/tmp/c.txt")])
        XCTAssertEqual(SelectionInput.read(pasteboard).files, ["/tmp/a b.txt", "/tmp/c.txt"])
        pasteboard.clearContents()
        pasteboard.setPropertyList(["/tmp/legacy.txt"], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))
        XCTAssertEqual(SelectionInput.read(pasteboard).files, ["/tmp/legacy.txt"])
    }

    @MainActor func testHotKeyRegistersAndUnregisters() {
        let key = GlobalHotKey()
        defer { key.stop() }
        key.register(.controlOptionSpace, saveChoice: false)
        XCTAssertTrue(key.errorMessage.isEmpty, key.errorMessage)
        key.register(.disabled, saveChoice: false)
        XCTAssertTrue(key.errorMessage.isEmpty)
        XCTAssertEqual(key.choice, .disabled)
    }
}
