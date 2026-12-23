import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

// The workspace snapshot holds only metadata. Original bytes live in clipboard_images.
struct ClipboardImage: Codable, Equatable {
    let id: String
    let type: String
    let width: Int
    let height: Int

    static let byteLimit = 64 * 1024 * 1024
    static let pixelLimit = 64_000_000

    init?(bytes: Data) {
        guard bytes.count <= Self.byteLimit,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let identifier = CGImageSourceGetType(source) as String?,
              UTType(identifier)?.conforms(to: .image) == true,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= Self.pixelLimit / height,
              CGImageSourceGetStatus(source) == .statusComplete else { return nil }
        self.width = width
        self.height = height
        type = identifier
        id = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func preview(_ bytes: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
