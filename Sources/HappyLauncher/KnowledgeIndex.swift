import Foundation

enum KnowledgeKind: String, CaseIterable, Codable, Sendable {
  case guide = "项目说明"
  case file = "工程文档"
  case code = "代码"
  case git = "Git"
  case feishu = "飞书"
  case note = "便签"
  case task = "待办"
  case job = "执行记录"
  case skill = "技能"
  var icon: String {
    switch self {
    case .guide: "book.closed"
    case .file: "doc.text"
    case .code: "chevron.left.forwardslash.chevron.right"
    case .git: "point.3.connected.trianglepath.dotted"
    case .feishu: "paperplane"
    case .note: "note.text"
    case .task: "checkmark.circle"
    case .job: "clock.arrow.circlepath"
    case .skill: "square.stack.3d.up"
    }
  }
}
struct KnowledgeHit: Identifiable, Sendable {
  var kind: KnowledgeKind
  var key: String
  var title: String
  var detail: String
  var text: String
  var date: Date?
  var score = 0
  var excerpt = ""
  var id: String { kind.rawValue + "/" + key }
}
struct KnowledgeQuery: Sendable {
  let terms: [String]
  let phrase: String
  let interest: KnowledgeKind?
  let history: Bool
  init(_ raw: String) {
    let q = String(raw.prefix(240)).lowercased()
    history = q.leHas("上次", "之前", "以前", "成功", "历史", "怎么解决", "怎么处理", "如何处理", "如何解决", "复用", "经验")
    if q.leHas("飞书", "wiki") {
      interest = .feishu
    } else if q.leHas("提交", "分支", "git", "仓库") {
      interest = .git
    } else if q.leHas("便签", "笔记") {
      interest = .note
    } else if q.leHas("待办", "任务") {
      interest = .task
    } else if q.leHas("技能", "怎么做") {
      interest = .skill
    } else if history {
      interest = .job
    } else if q.leHas("文档", "readme") {
      interest = .file
    } else {
      interest = nil
    }
    let simplified = q.leStrip(
      #"帮我|请问|搜索|查找|查一下|找一下|找出|关于|相关|上次|之前|以前|怎么解决|怎么处理|如何处理|如何解决|怎么做|的|有哪些|是什么|里面|记录|历史|经验|复用|成功|如何|[？?！!，,。:：；;「」\s]+"#,
      " "
    ).leTrim
    phrase = simplified
    let pieces = simplified.split(separator: " ").map(String.init)
    var result = [String]()
    for word in pieces {
      let cleaned = word.leStrip("飞书|便签|笔记|待办|任务|技能|文档|仓库|提交|分支|git", " ").leTrim
      let term = cleaned.isEmpty && interest == nil ? word : cleaned
      for segment in term.split(separator: " ") {
        let value = String(segment)
        if !result.contains(value) { result.append(value) }
      }
    }
    terms = Array(result.prefix(10))
  }
  // Surface an existing line, never manufacture a solution from unrelated excerpts.
  func passage(_ text: String) -> String? {
    var best: String?
    var score = 0
    var section = false
    for line in text.split(whereSeparator: \.isNewline).prefix(1500) {
      let value = String(line.prefix(500)).trimmingCharacters(in: .whitespaces)
      let hint = value.leHas(
        "解决", "处理方法", "处理步骤", "原因", "方案", "修复", "结论", "对策", "做法", "解决办法", "solution", "fix:")
      if value.hasPrefix("#") {
        section = hint
        continue
      }
      guard value.count >= 6 else { continue }
      var rank = (section ? 5 : 0) + (hint ? 4 : 0)
      rank += value.leHas("先", "再", "通过", "最后", "改为", "避免", "恢复", "检查") ? 2 : 0
      let matches = terms.filter { value.leHas($0) }.count
      rank += matches * 4
      if rank > score, rank >= 4 {
        score = rank
        best = String(value.prefix(160))
      }
    }
    return best
  }
  func rank(_ original: [KnowledgeHit]) -> [KnowledgeHit] {
    let groups = terms.map { term -> [String] in
      guard term.count >= 3, term.count <= 20, term.allSatisfy({ !$0.isASCII }) else { return [] }
      let chars = Array(term)
      return (1..<chars.count).map { String(chars[($0 - 1)...$0]) }
    }
    return original.compactMap { hit -> KnowledgeHit? in
      guard !Task.isCancelled else { return nil }
      var row = hit
      let title = (hit.title + " " + hit.detail).lowercased()
      let body = hit.text.lowercased()
      var matched = 0
      var needle = ""
      for (index, term) in terms.enumerated() {
        if title.contains(term) {
          row.score += 23
          matched += 1
          if needle.isEmpty { needle = term }
        } else if body.contains(term) {
          row.score += 11
          matched += 1
          if needle.isEmpty { needle = term }
        } else {
          let partial = groups[index].filter { title.contains($0) || body.contains($0) }
          if !partial.isEmpty, partial.count * 3 >= groups[index].count {
            matched += 1
            row.score += min(8, partial.count * 2)
            if needle.isEmpty { needle = partial[0] }
          }
        }
      }
      if !terms.isEmpty && matched == 0 { return nil }
      if terms.isEmpty, let interest, interest != hit.kind { return nil }
      if matched == terms.count && matched > 0 { row.score += 15 }
      if !phrase.isEmpty, title.contains(phrase) { row.score += 9 }
      if hit.kind == interest { row.score += 12 }
      if history && hit.kind == .job { row.score += 8 }
      if needle.isEmpty || !body.contains(needle) {
        needle = terms.first(where: { body.contains($0) }) ?? ""
      }
      let start: String.Index
      if !needle.isEmpty, let found = hit.text.range(of: needle, options: .caseInsensitive) {
        start =
          hit.text.index(found.lowerBound, offsetBy: -36, limitedBy: hit.text.startIndex)
          ?? hit.text.startIndex
      } else {
        start = hit.text.startIndex
      }
      row.excerpt =
        (start == hit.text.startIndex ? "" : "…")
        + String(hit.text[start...].prefix(128)).replacingOccurrences(of: "\n", with: " ")
      if history, [KnowledgeKind.guide, .file, .feishu, .note].contains(hit.kind),
        let quote = passage(hit.text)
      {
        row.excerpt = quote
      }
      return row
    }.sorted { a, b in
      if a.score != b.score { return a.score > b.score }
      return (a.date ?? .distantPast) > (b.date ?? .distantPast)
    }
  }
}

struct KnowledgePage: Codable, Sendable {
  var path: String
  var text: String
  var modified: Date?
  var stamp: String?
  var code: AtlasCode?
}
struct KnowledgeRoot: Codable, Equatable, Sendable {
  var path: String
  var identity: String
  init(_ url: URL) throws {
    let u = url.standardizedFileURL.resolvingSymlinksInPath()
    guard u.isFileURL, try FileKind.read(u) == .folder else {
      throw WorkspaceError.message("请选择工程目录。")
    }
    path = u.path
    identity = try LinkRequest.signature(u)
  }
  func resolve() throws -> URL {
    let u = URL(fileURLWithPath: path, isDirectory: true)
    guard try Self(u) == self else { throw WorkspaceError.message("已关联目录发生变化，请重新选择。") }
    return u
  }
  func file(_ relative: String) throws -> URL {
    let root = try resolve()
    let u = root.appendingPathComponent(relative).standardizedFileURL
    guard !relative.isEmpty, u.path.hasPrefix(root.path + "/"),
      u.resolvingSymlinksInPath().path == u.path,
      try FileKind.read(u) == .file
    else { throw WorkspaceError.message("文件不在原工程内或已失效。") }
    return u
  }
}
struct KnowledgeScan: Codable, Sendable {
  var date = Date()
  var pages = [KnowledgePage]()
  var limited = false
  var delta: AtlasDelta?
  static func read(_ folder: KnowledgeRoot, previous: KnowledgeScan? = nil, code: Bool = false)
    throws -> Self
  {
    var changes = AtlasDelta()
    var old = Dictionary(
      (previous?.pages ?? []).map { ($0.path, $0) }, uniquingKeysWith: { _, last in last })
    let root = try folder.resolve()
    let keys: Set<URLResourceKey> = [
      .isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey,
      .contentModificationDateKey, .attributeModificationDateKey, .fileResourceIdentifierKey,
    ]
    let skip: Set<String> = [
      "node_modules", "vendor", "pods", "library", "obj", "build", "dist", "target", "deriveddata",
      "temp", "logs", "cache", "packages", "__pycache__",
    ]
    guard
      let files = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: Array(keys),
        options: [.skipsHiddenFiles, .skipsPackageDescendants])
    else { throw WorkspaceError.message("无法索引工程目录。") }
    var output = Self()
    var seen = 0
    var size = 0
    for case let u as URL in files {
      try Task.checkCancellation()
      seen += 1
      if seen > 16000 || output.pages.count >= 180 || size >= 2 * 1024 * 1024 {
        output.limited = true
        break
      }
      guard let v = try? u.resourceValues(forKeys: keys), v.isSymbolicLink == false else {
        files.skipDescendants()
        continue
      }
      let name = u.lastPathComponent.lowercased()
      if v.isDirectory == true {
        if skip.contains(name) || files.level > 8 || name.contains("secret") {
          files.skipDescendants()
        }
        continue
      }
      let ext = u.pathExtension.lowercased()
      let isCode = code && AtlasCode.languages[ext] != nil
      guard v.isRegularFile == true,
        isCode || ["md", "txt", "rst", "markdown"].contains(ext),
        !name.leHas("secret", "token", "password", "credential", "密钥", "密码", "私钥"),
        (v.fileSize ?? Int.max) <= 262144
      else { continue }
      // Foundation may enumerate /var as /private/var. Compare the same URL representation.
      let canonical = u.resolvingSymlinksInPath().path
      guard canonical.hasPrefix(root.path + "/") else { continue }
      let relative = String(canonical.dropFirst(root.path.count + 1))
      guard let file = try? folder.file(relative) else { continue }
      let stamp = [
        String(v.fileSize ?? -1), String(v.contentModificationDate?.timeIntervalSince1970 ?? 0),
        String(v.attributeModificationDate?.timeIntervalSince1970 ?? 0),
        String(describing: v.fileResourceIdentifier),
      ].joined(separator: "/")
      if let cached = old[relative], cached.stamp == stamp, (cached.code != nil) == isCode,
        size + cached.text.utf8.count <= 2 * 1024 * 1024
      {
        changes.reused += 1
        output.pages.append(cached)
        size += cached.text.utf8.count
        if !isCode, (v.fileSize ?? 0) > cached.text.utf8.count { output.limited = true }
        old[relative] = nil
        continue
      }
      guard let data = try? Data(contentsOf: file),
        !data.contains(0),
        let content = String(data: data, encoding: .utf8), !content.isEmpty
      else { continue }
      let parsed = isCode ? AtlasCode.read(content, ext: ext) : nil
      let value = parsed?.outline ?? content
      let cap = min(49152, 2 * 1024 * 1024 - size)
      let text = String(decoding: value.utf8.prefix(cap), as: UTF8.self)
      if value.utf8.count > cap { output.limited = true }
      size += text.utf8.count
      if old.removeValue(forKey: relative) != nil {
        changes.changed += 1
      } else {
        changes.added += 1
      }
      output.pages.append(
        .init(
          path: relative, text: text, modified: v.contentModificationDate,
          stamp: cap == 49152 ? stamp : nil, code: parsed))
    }
    changes.removed = old.count
    output.delta = changes
    return output
  }
}
struct KnowledgeGit: Codable, Sendable {
  var date = Date()
  var branch: String
  var changes: Int
  var conflicts: Int
  var status: String
  var commits: [String]
  var timestamps: [String: Date]?
  static func read(_ root: KnowledgeRoot, token: ProcessCancellation) async throws -> Self {
    let url = try root.resolve()
    var request = LinkRequest(.changes)
    try request.bind(url)
    let result = try await LinkLocal.git(request, cancellation: token)
    guard case .string(let branch) = result.fields["branch"],
      case .integer(let changed) = result.fields["changed"],
      case .integer(let conflicts) = result.fields["conflicts"]
    else { throw WorkspaceError.message("Git 状态不可用。") }
    var commits = [String]()
    var times = [String: Date]()
    if result.fields["head"] != .string("(initial)") {
      let log = try await GitClient.checked(
        ["log", "-40", "--no-show-signature", "--format=%H%x09%as%x09%at%x09%s", "HEAD", "--"],
        path: url.path, cancellation: token)
      for line in log.split(separator: "\n") {
        let fields = line.split(separator: "\t", maxSplits: 3).map(String.init)
        if fields.count == 4, let time = Double(fields[2]) {
          times[fields[0]] = Date(timeIntervalSince1970: time)
          commits.append(
            String([fields[0], fields[1], fields[3]].joined(separator: "\t").prefix(720)))
        }
      }
    }
    _ = try root.resolve()
    return .init(
      branch: branch, changes: changed, conflicts: conflicts,
      status: String(result.record.text.prefix(12000)), commits: commits, timestamps: times)
  }
}
