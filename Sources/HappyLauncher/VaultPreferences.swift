import SwiftUI

// Only the launcher's own keys move. AppKit's system-managed preferences are left alone.
final class VaultPreferences: UserDefaults {
    nonisolated(unsafe) static let current = VaultPreferences(suiteName: "HappyLauncher.MemoryOnly")!
    private let lock = NSRecursiveLock()
    private var values = [String: Any]()
    private var vault: EncryptedVault?
    private let record = "preferences"
    private static let known: Set<String> = [
        "globalHotKey", "hasChosenStartShortcut", "assistantShortcut", "handoffShortcut", "shotShortcut",
        "searchShortcut", "dictationShortcut", "dictationAutoPaste", "hasSeenManagementV2", "startScreenDark",
        "managementFeatureOrder", "launcher.theme"
    ]
    func connect(_ db: EncryptedVault, legacy: UserDefaults? = nil) throws {
        try lock.withLock {
            var next = [String: Any]()
            if let data = try db.get(record) {
                guard let loaded = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                    throw WorkspaceError.message("偏好设置损坏。")
                }
                next = loaded
            }
            let old = legacy?.dictionaryRepresentation().filter { item in
                Self.known.contains(item.key) || ["search.","desktop.","music.","privacy."].contains(where: item.key.hasPrefix)
            } ?? [:]
            if !old.isEmpty {
                next.merge(old) { saved, _ in saved }
                let bytes = try PropertyListSerialization.data(fromPropertyList: next, format: .binary, options: 0)
                try db.put(bytes, record)
                guard try db.get(record) == bytes else { throw WorkspaceError.message("偏好迁移校验失败。") }
                for key in old.keys { legacy?.removeObject(forKey: key) }
            }
            values = next
            vault = db
        }
    }
    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String:Any]? { object(forKey: key) as? [String:Any] }
    override func set(_ value: Bool, forKey key: String) { set(value as Any, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any, forKey: key) }
    override func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }
    override func set(_ value: Any?, forKey key: String) {
        lock.withLock {
            values[key] = value
            if let vault {
                do {
                    try vault.put(PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0), record)
                } catch {
                    NotificationCenter.default.post(name: Self.failed, object: nil)
                }
            }
        }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
    static let changed = Notification.Name("HappyLauncherPreferencesChanged")
    static let failed = Notification.Name("HappyLauncherPreferencesSaveFailed")
}

@MainActor private final class PreferenceObserver: ObservableObject {
    static let shared = PreferenceObserver()
    private var token: NSObjectProtocol?
    init() {
        token = NotificationCenter.default.addObserver(forName: VaultPreferences.changed, object: nil, queue: .main) { _ in
            Task { @MainActor in Self.shared.objectWillChange.send() }
        }
    }
}

@propertyWrapper @MainActor struct VaultSetting<Value>: DynamicProperty {
    @ObservedObject private var observer = PreferenceObserver.shared
    let key: String
    let fallback: Value
    init(wrappedValue: Value, _ key: String) { self.key = key; fallback = wrappedValue }
    var wrappedValue: Value {
        get { VaultPreferences.current.object(forKey: key) as? Value ?? fallback }
        nonmutating set { VaultPreferences.current.set(newValue, forKey: key) }
    }
    var projectedValue: Binding<Value> { Binding(get: { wrappedValue }, set: { wrappedValue = $0 }) }
}
