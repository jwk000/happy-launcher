import SwiftUI
import UniformTypeIdentifiers

extension HandoffItem {
    @MainActor func provider() -> NSItemProvider {
        switch content {
        case .text(let value): return NSItemProvider(object:value as NSString)
        case .image(let image):
            let provider = NSItemProvider()
            provider.suggestedName = (image.name as NSString).deletingPathExtension + ".png"
            provider.registerDataRepresentation(forTypeIdentifier:UTType.png.identifier,visibility:.all) { completion in
                do { completion(try image.encoded(),nil) } catch { completion(nil,error) }
                return nil
            }
            return provider
        case .file(let ref):
            if let url = try? ref.resolvedURL() { return NSItemProvider(object:url as NSURL) }
            return NSItemProvider()
        }
    }
}

@MainActor
extension HandoffCenter {
    func drop(_ providers: [NSItemProvider], flow: HandoffFlow? = nil, reveal: Bool = false) -> Bool {
        guard !busy || flow == nil else { status = "请等待工作流结束"; return false }
        guard !providers.isEmpty, providers.count <= 100 else { status = "每次最多拖入 100 项"; return false }
        Task {
            do {
                var incoming: [HandoffItem] = []
                for provider in providers {
                    let types = provider.registeredTypeIdentifiers
                    guard Set(types).isDisjoint(with:WorkspaceStore.ignoredClipboardTypes) else {
                        throw WorkspaceError.message("内容带有私密标记。")
                    }
                    guard let type = [UTType.fileURL, .url, .image, .plainText].first(where: {
                        provider.hasItemConformingToTypeIdentifier($0.identifier)
                    }) else { throw WorkspaceError.message("无法读取拖入内容。") }
                    let preferred = type == .image ? [UTType.png.identifier,UTType.tiff.identifier] : [type.identifier]
                    let identifier = preferred.first(where:types.contains) ?? types.first { UTType($0)?.conforms(to:type) == true } ?? type.identifier
                    let data: Data = try await withCheckedThrowingContinuation { continuation in
                        _ = provider.loadDataRepresentation(forTypeIdentifier:identifier) { data,error in
                            if let data { continuation.resume(returning:data) }
                            else { continuation.resume(throwing:error ?? WorkspaceError.message("无法读取拖入内容。")) }
                        }
                    }
                    if type == .fileURL || type == .url {
                        guard let url = URL(dataRepresentation:data,relativeTo:nil) else { throw WorkspaceError.message("链接格式无效。") }
                        if url.isFileURL { incoming += try HandoffItem.files([url],source:"拖入") }
                        else { incoming.append(.init(.text(url.absoluteString),"链接")) }
                    } else if type == .image {
                        incoming.append(.init(.image(try ToolImage.load(data,name:provider.suggestedName ?? "拖入图像")),"拖入"))
                    } else {
                        let encoding: String.Encoding = identifier.contains("utf16") ? .utf16 : .utf8
                        guard let value = String(data:data,encoding:encoding), !value.isEmpty else { throw WorkspaceError.message("请使用纯文字或 UTF-8 文本。") }
                        incoming.append(.init(.text(value),"拖入"))
                    }
                    _ = try HandoffItem.checked(incoming)
                }
                try insert(incoming,onlyNew:flow != nil)
                if let flow { model.desktop.show(.handoff); run(flow,input:incoming) }
                else if reveal { model.desktop.show(.handoff) }
            } catch { status = error.localizedDescription; if flow != nil || reveal { model.desktop.show(.handoff) } }
        }
        return true
    }
}

extension View {
    func handoffDrop(_ center: HandoffCenter, flow: HandoffFlow? = nil, reveal: Bool = false) -> some View {
        modifier(HandoffDrop(center:center,flow:flow,reveal:reveal))
    }
}
private struct HandoffDrop: ViewModifier {
    let center: HandoffCenter
    let flow: HandoffFlow?
    let reveal: Bool
    @State private var hover = false
    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .onDrop(of:[UTType.fileURL,.url,.image,.plainText],isTargeted:$hover) { center.drop($0,flow:flow,reveal:reveal) }
            .overlay { if hover { RoundedRectangle(cornerRadius:13).strokeBorder(Color.launcherAccent,lineWidth:2).allowsHitTesting(false) } }
    }
}
