import Foundation
import ImageIO
import NiruxCore
import UniformTypeIdentifiers

extension NiruxCloud.Picture {
    /// The photo upright and light enough to send, without what the camera noted in it: the place, the time, the device.
    static func shrunk(_ source: CGImageSource) throws -> Self {
        for side in [maxSide, 1_400, 960] {
            try Task.checkCancellation()
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { break }
            let bytes = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else { break }
            CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
            if CGImageDestinationFinalize(output), let picture = Self(id: UUID(), format: .jpeg, bytes: bytes as Data) {
                return picture
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}
