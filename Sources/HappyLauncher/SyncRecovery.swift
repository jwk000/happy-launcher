import Foundation
import Network
import Security

struct SyncRecovery: Equatable {
    enum Phase { case connecting, connected, retrying, blocked, stopped }
    var phase: Phase
    var detail: String
    var attempt = 0
    var nextAttempt: Date?
    var connectedAt: Date?
    static func canRetry(_ error: Error) -> Bool {
        if case .transient = error as? LANError { return true }
        if let error = error as? NWError {
            switch error {
            case .posix, .dns: return true
            case .tls(let status): return [errSSLClosedAbort, errSSLClosedGraceful, errSSLClosedNoNotify].contains(status)
            default: return false
            }
        }
        return false
    }
    static func message(_ error: Error) -> String {
        guard let network = error as? NWError else { return error.localizedDescription }
        switch network {
        case .tls where canRetry(error): return "中转连接已关闭。"
        case .tls: return "中转证书校验或 TLS 协商失败，请核对证书指纹与有效期。"
        case .dns: return "无法解析中转地址，请检查网络或服务器地址。"
        case .posix(let code):
            switch code {
            case .ECONNREFUSED: return "连接被拒绝，请检查服务器和端口。"
            case .ETIMEDOUT: return "连接超时，请检查网络与对端状态。"
            case .ENETUNREACH, .EHOSTUNREACH, .ENETDOWN: return "网络不可达，正在等待网络恢复。"
            default: return "网络连接中断（错误 \(code.rawValue)）。"
            }
        default: return "网络连接失败，请检查网络与中转设置。"
        }
    }
    static func delay(_ attempt: Int) -> TimeInterval { min(60, pow(2, Double(min(6, max(1, attempt))))) }
}
