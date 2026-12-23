import XCTest

@testable import HappyLauncher

@MainActor final class KnowledgeTests: XCTestCase {
  func fresh() throws -> LauncherModel {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("knowledge-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    let m = LauncherModel(directory: dir)
    XCTAssertTrue(m.store.flush())
    return m
  }
  func tick(_ m: LauncherModel, _ count: Int = 1) async {
    for _ in 0..<count {
      await m.goals.tick()
      await m.engine.wait()
    }
  }
  func testWorkspaceAndExplicitScope() async throws {
    let m = try fresh()
    let k = m.knowledge
    let a = try k.create("A", guide: "仅 A 可见")
    let b = try k.create("B", guide: "只关联 B")
    XCTAssertThrowsError(try k.create("a"))
    XCTAssertEqual(k.context("「A」 发布").0?.id, a.id)
    XCTAssertNil(k.context("「未知」 发布").0)
    XCTAssertEqual(k.context("默认").0?.id, b.id)
    try k.select(a.id)
    XCTAssertEqual(ProjectKnowledge(m).current?.id, a.id)
    let old = k.space
    let another = Workspace(name: "另一个")
    m.store.update {
      $0.workspaces.append(another)
      $0.activeWorkspaceID = another.id
    }
    XCTAssertTrue(k.projects.isEmpty)
    _ = try k.create("A", guide: "其他空间")
    XCTAssertTrue(k.hits(a).isEmpty)
    XCTAssertThrowsError(try k.project(a.id))
    m.store.update { $0.activeWorkspaceID = old }
    XCTAssertEqual(k.projects.count, 2)
    XCTAssertEqual(k.current?.guide, "仅 A 可见")
    m.assistant.suggest("小乐，帮我查项目「A」 上次发布")
    XCTAssertEqual(m.assistant.knowledgeQuery, "「A」 上次发布")
    XCTAssertTrue(m.goals.jobs.isEmpty)
  }
  func testLocalIndexSafetyAndRefresh() async throws {
    let m = try fresh()
    let k = m.knowledge
    let fm = FileManager.default
    let dir = m.dataDirectory.appendingPathComponent("工程")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    func write(_ name: String, _ text: String) throws {
      try Data(text.utf8).write(to: dir.appendingPathComponent(name))
    }
    try write("交付.md", "# 发布问题复盘\n\n## 处理方法\n先校验资源清单，再补齐验收截图。")
    try write(".private.md", "secret")
    try write("token.txt", "secret")
    try write("private.json", "secret")
    try write("big.md", String(repeating: "X", count: 300000))
    try fm.createDirectory(
      at: dir.appendingPathComponent("node_modules"), withIntermediateDirectories: true)
    try write("node_modules/x.md", "secret")
    let outside = m.dataDirectory.appendingPathComponent("outside.md")
    try Data("secret".utf8).write(to: outside)
    try fm.createSymbolicLink(
      at: dir.appendingPathComponent("other.md"), withDestinationURL: outside)
    let folder = try KnowledgeRoot(dir)
    XCTAssertThrowsError(try folder.file("../outside.md"))
    XCTAssertThrowsError(try folder.file("other.md"))
    let p = try k.create("演示", folder: folder)
    try await k.refresh(p.id, source: .folder)
    let live = try k.project(p.id)
    XCTAssertEqual(live.scan?.pages.count, 1)
    let results = await k.search(live, "上次怎么处理发布问题")
    XCTAssertEqual(results.first?.excerpt, "先校验资源清单，再补齐验收截图。")
    try write("交付.md", "新版本")
    try await k.refresh(p.id, source: .folder)
    XCTAssertEqual(try k.project(p.id).scan?.pages.first?.text, "新版本")
    try k.edit(p.id) { $0.directory(nil) }
    XCTAssertNil(try k.project(p.id).scan)
    XCTAssertTrue(fm.fileExists(atPath: dir.appendingPathComponent("交付.md").path))
  }
  func testGitHistoryAndBinding() async throws {
    let m = try fresh()
    let k = m.knowledge
    let dir = m.dataDirectory.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    _ = try await GitClient.checked(["init", "-q", "-b", "main"], path: dir.path)
    _ = try await GitClient.checked(
      [
        "-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c",
        "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm",
        "修复版本清单",
      ], path: dir.path)
    try Data("x".utf8).write(to: dir.appendingPathComponent("file"))
    let repo = try KnowledgeRoot(dir)
    let p = try k.create("演示", repo: repo)
    try await k.refresh(p.id, source: .repo)
    let live = try k.project(p.id)
    XCTAssertEqual(live.git?.changes, 1)
    let r = await k.search(live, "Git 版本清单")
    XCTAssertEqual(r.first?.title, "修复版本清单")
    let next = try XCTUnwrap(k.suggestions(live, hit: r.first).first)
    let grants = try k.prepare(next.card.recipe.grants(m.engine.catalog), in: live, hit: r.first)
    XCTAssertEqual(grants.count, 2)
    XCTAssertTrue(grants.allSatisfy { $0.link?.path == repo.path })
    try k.edit(p.id) { $0.repository(nil) }
    XCTAssertThrowsError(try k.prepare(grants, in: live, hit: nil))
  }
  func testFeishuCacheAndLossOfAccess() async throws {
    let m = try fresh()
    let k = m.knowledge
    XCTAssertThrowsError(try KnowledgeDocument("x", address: "https://evil.test/docx/abc"))
    let doc = try KnowledgeDocument(
      "验收", address: "https://team.feishu.cn/wiki/Test01?private=token")
    XCTAssertFalse(doc.url.contains("private"))
    let p = try k.create("项目")
    try k.edit(p.id) { $0.documents.append(doc) }
    k.fetch = { req, _ in
      try await LinkFeishu.read(req.url()) { argv in
        if argv.contains("get-wiki-node") {
          return CommandResult(
            exitCode: 0, output: #"{"ok":true,"data":{"obj_type":"docx","obj_token":"abc"}}"#)
        }
        return CommandResult(
          exitCode: 0,
          output: #"{"ok":true,"data":{"document_id":"abc","content":"这是验收清单\n- [ ] 完成资源校验"}}"#)
      }
    }
    try await k.refresh(p.id, source: .document(doc.id))
    k.fetch = { _, _ in throw WorkspaceError.message("权限已失效") }
    do {
      try await k.refresh(p.id, source: .document(doc.id))
      XCTFail()
    } catch {}
    let persisted = try ProjectKnowledge(m).project(p.id)
    let matches = await k.search(persisted, "飞书 资源校验")
    XCTAssertEqual(matches.first?.key, doc.id.uuidString)
    XCTAssertTrue(m.planner.ordered.isEmpty)
    XCTAssertEqual(
      try k.prepare([EngineGrant(.document)], in: persisted, hit: matches.first).first?.link?
        .address, doc.url)
    try k.edit(p.id) { $0.documents = [] }
    XCTAssertTrue(try k.project(p.id).documents.isEmpty)
  }
  func testLiveNotesAndTaskBoundaries() async throws {
    let m = try fresh()
    let k = m.knowledge
    let note = m.store.createNote(title: "同名", text: "ABC文档")
    let a = PlanItem(title: "A工作", project: "one")
    let b = PlanItem(title: "B工作")
    m.planner.save(a)
    m.planner.save(b)
    let p = try k.create("A", entry: "one")
    try k.edit(p.id) { $0.notes.insert(note) }
    let q = try k.create("B")
    try k.edit(q.id) { $0.tasks.insert(b.id) }
    let current = try k.project(p.id)
    XCTAssertEqual(k.tasks(current).map(\.id), [a.id])
    XCTAssertFalse(k.recap(current).contains("B工作"))
    XCTAssertFalse(k.hits(try k.project(q.id)).contains { $0.key == note })
    m.store.update { $0.notes[0].text = "刷新后的正文" }
    let results = await k.search(current, "刷新后的正文")
    XCTAssertEqual(results.first?.key, note)
    let card = SkillCard.templates[0]
    let run = EngineRun(
      grants: try card.recipe.grants(m.engine.catalog), limit: 12, skill: card.recipe,
      project: p.binding)
    try m.engine.start("晨间简报", run: run)
    await tick(m, 2)
    XCTAssertEqual(m.goals.current?.engine?.available["s1.titles"], .strings(["A工作"]))
    XCTAssertThrowsError(try k.remove(p.id))
    XCTAssertTrue(k.jobs(q).isEmpty)
  }

  func testReuseAndAutoLink() async throws {
    let m = try fresh()
    let k = m.knowledge
    let p = try k.create("A")
    let card = SkillCard(name: "归档", recipe: .init(nodes: [.init("core.note")]))
    let saved = try m.skills.save(card)
    try k.edit(p.id) { $0.skills.insert(saved.id) }
    let run = EngineRun(
      grants: try card.recipe.grants(m.engine.catalog), seed: ["text": .string("本次正文")], limit: 12,
      skill: card.recipe, project: p.binding)
    try m.engine.start("归档记录", run: run)
    await tick(m)
    let j = try XCTUnwrap(m.goals.current)
    m.engine.accept(j.id, stepID: j.current!.id)
    await m.engine.wait()
    await tick(m)
    let live = try k.project(p.id)
    XCTAssertTrue(live.notes.contains(m.store.data.notes[0].id))
    let hits = await k.search(live, "上次归档")
    let step = try XCTUnwrap(
      k.suggestions(live, query: "归档", hit: hits.first { $0.kind == .job }).first)
    XCTAssertEqual(step.history, j.id)
    XCTAssertFalse(EngineJSON.show(step.card).contains("本次正文"))
    try k.remove(p.id)
    XCTAssertThrowsError(try m.engine.start("失效", run: run))
    XCTAssertTrue(m.store.data.notes.contains { $0.text == "本次正文" })
  }
  func testCorruptKnowledgeProtected() throws {
    let m = try fresh()
    let data = Data("broken".utf8)
    try VaultRecord(m.knowledge.url).write(data)
    let k = ProjectKnowledge(m)
    XCTAssertThrowsError(try k.create("test"))
    XCTAssertEqual(try VaultRecord(k.url).read(), data)
  }
}
