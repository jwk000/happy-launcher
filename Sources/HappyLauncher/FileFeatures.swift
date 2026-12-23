import AppKit

// Bookmarks follow renamed resources; the stored path remains available for repair and history.
struct FileReference: Codable, Equatable {
    var location: String
    var bookmark: Data?
    var favoriteID: String?
    var stagedBytes: Int64?
    init(staged: URL, bytes: Int) {
        location = staged.path
        stagedBytes = Int64(bytes)
    }

    init(url: URL, favoriteID: String? = nil) throws {
        guard url.isFileURL else { throw WorkspaceError.message("请选择本机文件或文件夹。") }
        _ = try FileKind.read(url)
        location = url.standardizedFileURL.path
        bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        self.favoriteID = favoriteID
    }
    init(favorite: Favorite) throws {
        guard !favorite.isWeb else { throw WorkspaceError.message("网址不能用于文件比较。") }
        try self.init(url: favorite.resolvedURL(), favoriteID: favorite.id)
    }
    func resolvedURL(favorites: [Favorite] = []) throws -> URL {
        if let favoriteID, let favorite = favorites.first(where: { $0.id == favoriteID }) {
            guard !favorite.isWeb else { throw WorkspaceError.message("比较对象不能是网址。") }
            return try favorite.resolvedURL()
        }
        return try Favorite(title: "", location: location, isWeb: false, bookmark: bookmark).resolvedURL()
    }
    var name: String { URL(fileURLWithPath: location).lastPathComponent }
}

enum FileKind: String, Codable, CaseIterable {
    case file = "文件", folder = "文件夹", web = "网址"
    var icon: String { switch self { case .file: "doc"; case .folder: "folder"; case .web: "link" } }
    static func read(_ url: URL) throws -> FileKind {
        guard url.isFileURL else { throw WorkspaceError.message("请选择本机文件或文件夹。") }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        if values.isDirectory == true { return .folder }
        guard values.isRegularFile == true else { throw WorkspaceError.message("不支持此类资源，请选择普通文件或文件夹。") }
        return .file
    }
}

extension Favorite {
    var kind: FileKind {
        if isWeb { return .web }
        return (try? FileKind.read(resolvedURL())) ?? fileKind ?? .file
    }
    var availabilityError: String? {
        do { _ = try resolvedURL(); return nil } catch { return error.localizedDescription }
    }
    var currentLocation: String { (try? resolvedURL()).map { $0.isFileURL ? $0.path : $0.absoluteString } ?? location }
}

enum CompareMode: String, Codable, CaseIterable {
    case files = "文件比较", folders = "目录比较", merge = "文件合并"
    var kind: FileKind { self == .folders ? .folder : .file }
}
struct ComparisonPreset: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var title: String
    var mode: CompareMode
    var left: FileReference
    var right: FileReference
    var ancestor: FileReference?
    // Keep the explicit output destination: a later rename must not redirect a saved merge.
    var outputPath: String?
    var searchText: String { [title, left.location, right.location, ancestor?.location ?? "", outputPath ?? ""].joined(separator: " ") }
}
struct ComparisonHistory: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var createdAt = Date()
    var comparison: ComparisonPreset
    var status: String
    var message: String
}
enum FilesPage: String, CaseIterable { case favorites = "收藏", compare = "比较 / 合并", presets = "预设", history = "历史" }

struct CompareInvocation: Equatable {
    var executable: URL
    var arguments: [String]
    var left: URL
    var right: URL
    var ancestor: URL?
    var output: URL?
}
enum BeyondCompare {
    static let bundleID = "com.ScooterSoftware.BeyondCompare"
    static func executable(in app: URL) throws -> URL {
        guard Bundle(url: app)?.bundleIdentifier == bundleID else {
            throw WorkspaceError.message("请选择已安装的 Beyond Compare.app。")
        }
        let executable = app.appendingPathComponent("Contents/MacOS/bcomp")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw WorkspaceError.message("Beyond Compare 安装不完整，找不到可执行文件。")
        }
        return executable
    }
    static func validate(_ preset: ComparisonPreset, favorites: [Favorite]) throws -> (URL, URL) {
        let left: URL, right: URL
        do { left = try preset.left.resolvedURL(favorites: favorites) }
        catch { throw WorkspaceError.message("左侧不可用：\(error.localizedDescription)") }
        do { right = try preset.right.resolvedURL(favorites: favorites) }
        catch { throw WorkspaceError.message("右侧不可用：\(error.localizedDescription)") }
        for (side, url) in [("左侧", left), ("右侧", right)] {
            guard try FileKind.read(url) == preset.mode.kind else {
                throw WorkspaceError.message("\(side)类型不匹配；\(preset.mode.rawValue)需要两个\(preset.mode.kind.rawValue)。")
            }
            guard FileManager.default.isReadableFile(atPath: url.path) else {
                throw WorkspaceError.message("\(side)没有读取权限：\(url.path)")
            }
        }
        guard left.resolvingSymlinksInPath().standardizedFileURL.path != right.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw WorkspaceError.message("两侧指向同一个对象，请选择不同的文件或文件夹。")
        }
        if preset.mode == .merge { _ = try mergeResources(preset, favorites: favorites, inputs: [left, right]) }
        return (left, right)
    }
    static func invocation(_ preset: ComparisonPreset, favorites: [Favorite], app: URL) throws -> CompareInvocation {
        let (left, right) = try validate(preset, favorites: favorites)
        // Arguments are passed directly, never through a shell. Absolute paths cannot become CLI switches or scripts.
        var arguments = ["-ro"] + (preset.mode == .folders ? ["-fv=Folder Compare"] : [])
        var ancestor: URL?, output: URL?
        if preset.mode == .merge {
            (ancestor, output) = try mergeResources(preset, favorites: favorites, inputs: [left, right])
            arguments = ["-fv=Text Merge", "-ro1", "-ro2", "-ro3", "-mergeoutput=\(output!.path)"]
            if let ancestor { arguments.append("-center=\(ancestor.path)") }
        }
        arguments += [left.path, right.path]
        return CompareInvocation(executable: try executable(in: app), arguments: arguments, left: left, right: right, ancestor: ancestor, output: output)
    }
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        if a.resolvingSymlinksInPath().standardizedFileURL.path == b.resolvingSymlinksInPath().standardizedFileURL.path { return true }
        let keys: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        if let x = try? a.resourceValues(forKeys: keys).fileResourceIdentifier as? NSObject,
           let y = try? b.resourceValues(forKeys: keys).fileResourceIdentifier as? NSObject { return x == y }
        return false
    }
    static func mergeResources(_ preset: ComparisonPreset, favorites: [Favorite], inputs: [URL]) throws -> (URL?, URL) {
        let fm = FileManager.default
        var ancestor: URL?
        if let reference = preset.ancestor {
            ancestor = try reference.resolvedURL(favorites: favorites)
            guard try FileKind.read(ancestor!) == .file, fm.isReadableFile(atPath: ancestor!.path) else {
                throw WorkspaceError.message("祖先必须是可读取的普通文件。")
            }
        }
        guard let path = preset.outputPath, (path as NSString).isAbsolutePath else {
            throw WorkspaceError.message("请选择独立的合并输出文件。")
        }
        let output = URL(fileURLWithPath: path).standardizedFileURL
        guard !(inputs + [ancestor].compactMap { $0 }).contains(where: { sameFile($0, output) }) else {
            throw WorkspaceError.message("输出不能覆盖左侧、右侧或祖先文件，包括它们的链接。")
        }
        let parent = output.deletingLastPathComponent()
        guard try FileKind.read(parent) == .folder, fm.isWritableFile(atPath: parent.path) else {
            throw WorkspaceError.message("输出目录不存在或没有写入权限。")
        }
        // Reject symbolic links even when dangling; the destination must remain explicit.
        if (try? fm.destinationOfSymbolicLink(atPath: output.path)) != nil {
            throw WorkspaceError.message("输出不能是符号链接，请选择独立文件。")
        }
        if fm.fileExists(atPath: output.path) {
            guard try FileKind.read(output) == .file, fm.isWritableFile(atPath: output.path) else {
                throw WorkspaceError.message("输出必须是可写的普通文件，不能是目录。")
            }
        }
        return (ancestor, output)
    }
    static func shellQuoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

@MainActor
extension WorkspaceStore {
    var comparisonPresets: [ComparisonPreset] { data.comparisonPresets ?? [] }
    var comparisonHistory: [ComparisonHistory] { data.comparisonHistory ?? [] }
    @discardableResult func saveComparison(_ preset: ComparisonPreset) throws -> String {
        guard !isReadOnly else { throw WorkspaceError.message("工作空间为只读，无法保存预设。") }
        _ = try BeyondCompare.validate(preset, favorites: data.favorites)
        guard !preset.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceError.message("请填写预设名称。")
        }
        update { state in
            if state.comparisonPresets == nil { state.comparisonPresets = [] }
            if let i = state.comparisonPresets?.firstIndex(where: { $0.id == preset.id }) { state.comparisonPresets?[i] = preset }
            else { state.comparisonPresets?.insert(preset, at: 0) }
        }
        return preset.id
    }
    func recordComparison(_ history: ComparisonHistory) {
        update { state in
            if state.comparisonHistory == nil { state.comparisonHistory = [] }
            state.comparisonHistory?.insert(history, at: 0)
            state.comparisonHistory = Array((state.comparisonHistory ?? []).prefix(200))
        }
    }
    func clearComparisonHistory() { update { $0.comparisonHistory = [] } }
    func relocateFavorite(_ id: String, to url: URL) throws {
        guard let original = data.favorites.first(where: { $0.id == id }), !original.isWeb else { return }
        let kind = try FileKind.read(url)
        if let expected = original.fileKind, kind != expected {
            throw WorkspaceError.message("原收藏为\(expected.rawValue)，请选择同类型对象。")
        }
        let reference = try FileReference(url: url)
        update { state in
            if let i = state.favorites.firstIndex(where: { $0.id == id }) {
                state.favorites[i].location = reference.location
                state.favorites[i].bookmark = reference.bookmark
                state.favorites[i].fileKind = kind
            }
        }
    }
    func removeFavorites(_ ids: Set<String>) {
        let removed = data.favorites.filter { ids.contains($0.id) }
        func detached(_ resource: FileReference) -> FileReference {
            guard let favorite = removed.first(where: { $0.id == resource.favoriteID }) else { return resource }
            var copy = resource
            copy.location = favorite.currentLocation; copy.bookmark = favorite.bookmark; copy.favoriteID = nil
            return copy
        }
        update { state in
            state.comparisonPresets = state.comparisonPresets?.map { preset in
                var copy = preset; copy.left = detached(preset.left); copy.right = detached(preset.right); copy.ancestor = preset.ancestor.map(detached); return copy
            }
            state.favorites.removeAll { ids.contains($0.id) }
        }
    }
    func refreshFavorites() {
        var favorites = data.favorites
        for i in favorites.indices where !favorites[i].isWeb {
            guard let url = try? favorites[i].resolvedURL(), let kind = try? FileKind.read(url) else { continue }
            if favorites[i].location != url.path {
                favorites[i].location = url.path
                favorites[i].bookmark = (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)) ?? favorites[i].bookmark
            }
            favorites[i].fileKind = kind
        }
        if favorites != data.favorites { update { $0.favorites = favorites } }
    }
}
