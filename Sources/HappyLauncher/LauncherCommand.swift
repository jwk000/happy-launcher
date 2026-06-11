import Foundation

struct LauncherConfig: Codable {
    var commands: [LauncherCommand]
}

struct LauncherCommand: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var description: String?
    var script: String
    var workingDirectory: String?
    var environment: [String: String]?
}
