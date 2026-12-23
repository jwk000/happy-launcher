import AppKit
import XCTest
@testable import HappyLauncher

final class ProjectsGitRuntimeTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("HappyLauncherProjects-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private func git(_ args: [String], _ path: URL) async throws -> String {
        try await GitClient.checked(["-c", "user.name=Launcher Test", "-c", "user.email=launcher@example.invalid", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args, path: path.path)
    }
    private func repository() async throws -> URL {
        let root = try directory()
        _ = try await git(["init", "-b", "main"], root)
        try Data("base\n".utf8).write(to: root.appendingPathComponent("value.txt"))
        _ = try await git(["add", "."], root); _ = try await git(["commit", "-m", "base"], root)
        return root
    }
    func testUTF8DecoderHandlesEveryByteBoundary() {
        let original = "中文🙂abc\n"
        var decoder = UTF8Chunks(), result = ""
        for byte in original.utf8 { result += decoder.decode(Data([byte])) }
        result += decoder.decode(Data(), final: true)
        XCTAssertEqual(result, original)
    }
    func testStreamingArrivesBeforeProcessExitsAndCancelStopsChildren() async throws {
        let root = try directory(), marker = root.appendingPathComponent("must-not-exist")
        let cancellation = ProcessCancellation()
        let command = LauncherCommand(id: "stream", name: "stream", script: "(sleep 2; printf leaked > \"$HL_PARAM_marker\") & printf ready; wait")
        let start = Date()
        let result = try await ShellRunner.run(command: command, environment: ["HL_PARAM_marker": marker.path], cancellation: cancellation) { chunk in
            if chunk.contains("ready") { cancellation.cancel() }
        }
        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.output.contains("ready"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.8)
        try await Task.sleep(for: .milliseconds(2200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }
    func testCancellationEscalatesAndStopsWorkflowBeforeNextStep() async throws {
        let cancellation = ProcessCancellation()
        var command = LauncherCommand(id: "cancel", name: "cancel", script: "")
        command.kind = .workflow
        command.steps = [WorkflowStep(name: "first", script: "trap '' TERM; printf ready; sleep 30"), WorkflowStep(name: "forbidden", script: "printf WRONG")]
        let result = try await WorkflowRunner.run(command: command, values: [:], input: CommandInput(), cancellation: cancellation) { event in
            if case .output(let text) = event, text.contains("ready") { cancellation.cancel() }
        }
        XCTAssertTrue(result.cancelled)
        XCTAssertFalse(result.output.contains("WRONG"))
    }
    func testOutputLimitAndInvalidProcessArguments() async throws {
        let result = try await ProcessRunner.run(executable: "/usr/bin/head", arguments: ["-c", "1100000", "/dev/zero"])
        XCTAssertEqual(result.output.utf8.count, ProcessRunner.outputLimit)
        XCTAssertTrue(result.truncated)
        do { _ = try await ProcessRunner.run(executable: "/bin/echo", arguments: ["bad\0arg"]); XCTFail("NUL must fail") } catch {}
    }
    func testTaskCancellationWaitsForActualProcessExit() async throws {
        let token = ProcessCancellation()
        let task = Task {
            try await ProcessRunner.run(executable: "/bin/zsh", arguments: ["-c", "trap '' TERM; printf ready; sleep 30"], cancellation: token)
        }
        try await Task.sleep(for: .milliseconds(150))
        let started = Date()
        task.cancel()
        let result = try await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 1)
        XCTAssertEqual(result.exitCode, 137)
    }
    func testGitPorcelainRenameConflictAndUnusualPaths() throws {
        let text = "# branch.oid abc\0# branch.head main\0# branch.upstream origin/main\0# branch.ab +2 -3\02 R. N... 100644 100644 100644 abc def R100 new\nname\0old name\0? file\nname\0u UU N... modes hashes conflict\0"
        let status = try GitSnapshot.parse(text)
        XCTAssertEqual(status.branch, "main"); XCTAssertEqual(status.upstream, "origin/main")
        XCTAssertEqual(status.changed, 3); XCTAssertEqual(status.conflicts, 1)
        XCTAssertEqual(status.ahead, 2); XCTAssertEqual(status.behind, 3)
        XCTAssertThrowsError(try status.validateMutation(update: true))
    }
    func testGitSwitchValidatesDirtyDetachedAndChangedPlans() async throws {
        let root = try await repository()
        _ = try await git(["branch", "feature/test"], root)
        let clean = try await GitClient.status(root.path)
        XCTAssertEqual(clean.changed, 0)
        try await GitClient.switchBranch("feature/test", path: root.path, expected: clean, cancellation: ProcessCancellation()) { _ in }
        let switched = try await GitClient.status(root.path)
        XCTAssertEqual(switched.branch, "feature/test")
        do { try await GitClient.switchBranch("main", path: root.path, expected: clean, cancellation: ProcessCancellation()) { _ in }; XCTFail("stale plan") } catch {}
        try Data("modified".utf8).write(to: root.appendingPathComponent("value.txt"))
        let dirty = try await GitClient.status(root.path)
        XCTAssertEqual(dirty.changed, 1)
        do { try await GitClient.switchBranch("main", path: root.path, expected: dirty, cancellation: ProcessCancellation()) { _ in }; XCTFail("dirty worktree") } catch {}
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("value.txt"), encoding: .utf8), "modified")
        _ = try await git(["checkout", "--", "value.txt"], root)
        _ = try await git(["checkout", "--detach"], root)
        let detached = try await GitClient.status(root.path)
        XCTAssertTrue(detached.detached)
        XCTAssertThrowsError(try detached.validateMutation(update: true))
    }
    func testFastForwardUpdateAndDivergenceProtectionWithLocalRemote() async throws {
        let root = try await repository(), base = try directory()
        let remote = base.appendingPathComponent("remote.git"), other = base.appendingPathComponent("other")
        _ = try await git(["clone", "--bare", root.path, remote.path], base)
        _ = try await git(["remote", "add", "origin", remote.path], root)
        _ = try await git(["fetch", "origin"], root)
        _ = try await git(["branch", "--set-upstream-to=origin/main", "main"], root)
        _ = try await git(["clone", remote.path, other.path], base)
        try Data("remote\n".utf8).write(to: other.appendingPathComponent("value.txt"))
        _ = try await git(["commit", "-am", "remote"], other); _ = try await git(["push", "origin", "main"], other)
        let before = try await GitClient.status(root.path)
        try await GitClient.update(root.path, expected: before, cancellation: ProcessCancellation()) { _ in }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("value.txt"), encoding: .utf8), "remote\n")
        try Data("local\n".utf8).write(to: root.appendingPathComponent("local.txt")); _ = try await git(["add", "."], root); _ = try await git(["commit", "-m", "local"], root)
        try Data("remote2\n".utf8).write(to: other.appendingPathComponent("value.txt")); _ = try await git(["commit", "-am", "remote2"], other); _ = try await git(["push", "origin", "main"], other)
        let divergent = try await GitClient.status(root.path)
        do { try await GitClient.update(root.path, expected: divergent, cancellation: ProcessCancellation()) { _ in }; XCTFail("must reject divergence") } catch {}
        let after = try await GitClient.status(root.path)
        XCTAssertEqual(after.head, divergent.head)
        XCTAssertEqual(after.ahead, 1); XCTAssertEqual(after.behind, 1)
    }
    func testWorktreeBindingAndMissingUpstream() async throws {
        let root = try await repository(), holder = try directory(), worktree = holder.appendingPathComponent("工作树 ' $(literal)")
        _ = try await git(["worktree", "add", "-b", "another", worktree.path], root)
        let detected = try await GitClient.root(worktree.path)
        XCTAssertTrue(BeyondCompare.sameFile(URL(fileURLWithPath: detected), worktree))
        let state = try await GitClient.status(worktree.path)
        XCTAssertEqual(state.branch, "another")
        XCTAssertThrowsError(try state.validateMutation(update: true))
        let primary = try await GitClient.status(root.path)
        XCTAssertEqual(primary.branch, "main")
    }
    @MainActor func testProjectPathsTemporaryWindowAndSchemaFourMigration() throws {
        let root = try directory(), workspace = root.appendingPathComponent("same name.code-workspace")
        try Data("{\"folders\":[]}".utf8).write(to: workspace)
        let args = try ProjectPaths.codeArguments(root)
        XCTAssertEqual(args.prefix(2), ["--new-window", "--folder-uri"])
        XCTAssertFalse(args.contains("--reuse-window"))
        XCTAssertEqual(try ProjectPaths.codeArguments(workspace)[1], "--file-uri")
        let wrong = root.appendingPathComponent("file.txt"); try Data().write(to: wrong)
        XCTAssertThrowsError(try ProjectPaths.validate(wrong))
        let dataDir = root.appendingPathComponent("data"), database = try WorkspaceDatabase(directory: dataDir)
        var old = WorkspaceData(); old.version = 4; old.notes = [NoteDocument(title: "keep", text: "original")]
        try database.save(old)
        let store = WorkspaceStore(directory: dataDir), controller = ProjectController(store: store)
        XCTAssertEqual(store.data.version, WorkspaceData.currentVersion); XCTAssertEqual(store.data.notes, old.notes)
        XCTAssertTrue(VaultRecord(dataDir.appendingPathComponent("workspace-v4-backup.json")).exists())
        try controller.addProject(root)
        try controller.addProject(root)
        XCTAssertEqual(controller.entries.count, 1)
        let entry = try XCTUnwrap(controller.selected)
        store.pin(kind: "project", sourceID: entry.id, workspaceID: store.activeWorkspace.id, group: store.activeWorkspace.groups[0], size: .medium)
        controller.save(ProjectEntry(title: "old window", kind: "window", appBundleID: "example.app", windowSession: "expired", windowID: "1"))
        XCTAssertTrue(controller.status(controller.entries.last!).contains("失效"))
        XCTAssertTrue(store.flush())
        let reopened = WorkspaceStore(directory: dataDir)
        XCTAssertEqual(reopened.data.projects?.count, 2)
        controller.remove(entry)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(store.data.cards.first?.sourceID, entry.id)
    }
}
