import Foundation
import Darwin

struct SyncTransferProgress: Equatable {
    let outgoing: Bool
    let total: Int
    let resumedAt: Int
    var confirmed: Int
    var complete = false
    var fraction: Double { Double(confirmed) / Double(max(total, 1)) }
}

struct SyncReceipt: Codable, Equatable {
    let batch: String
    let size: Int
    let digest: String
    let kinds: Set<String>
}

// One private, bounded incoming snapshot per authenticated peer. Never use a wire ID as a path.
final class SyncCheckpoint {
    let id: String
    let size: Int
    let digest: String
    let committed: Bool
    private(set) var bytes = Data()
    private var record: VaultRecord?
    var confirmed: Int { committed ? size : bytes.count }
    var proof: String { committed ? digest : SyncCodec.hash(bytes) }

    static func url(_ root: URL, peer: String) -> URL {
        root.appendingPathComponent("sync-partials").appendingPathComponent(SyncCodec.hash(Data(peer.utf8)))
    }
    init(id: String, size: Int, digest: String, committed: Bool, url: URL?) throws {
        self.id = id
        self.size = size
        self.digest = digest
        self.committed = committed
        guard let url, !committed else { return }
        let storage = VaultRecord(url)
        record = storage
        let header = Data(digest.utf8)
        if storage.exists() {
            let saved = try storage.read()
            if saved.count <= size + header.count, saved.starts(with: header) {
                bytes = Data(saved.dropFirst(header.count))
                return
            }
        }
        try storage.write(header)
    }
    func append(_ data: Data) throws {
        guard !committed, !data.isEmpty, data.count <= 100_000, bytes.count + data.count <= size else {
            throw LANError.message("配置块大小无效。")
        }
        try record?.write(Data(digest.utf8) + bytes + data)
        bytes.append(data)
    }
}
