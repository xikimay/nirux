import ImageIO
import NiruxCore
import UniformTypeIdentifiers
import XCTest
@testable import NiruxPhoneModel

final class PhonePhotoTests: XCTestCase {
    /// Noise, which compresses worst, on its side as a camera writes it.
    private func photo(width: Int, height: Int) throws -> CGImageSource {
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: try XCTUnwrap(CGDataProvider(data: pixels as CFData)), decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let bytes = NSMutableData()
        let file = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(file, image, [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 12.5, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:02 03:04:05"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Camera"]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        return try XCTUnwrap(CGImageSourceCreateWithData(bytes, nil))
    }

    private func properties(_ source: CGImageSource) throws -> [CFString: Any] {
        try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    func testAPhotoGoesUprightAndLightWithoutItsPlaceTimeOrDevice() throws {
        let taken = try photo(width: 2_400, height: 1_800)
        XCTAssertNotNil(try properties(taken)[kCGImagePropertyGPSDictionary])

        let sent = try NiruxCloud.Picture.shrunk(taken)

        let source = try XCTUnwrap(CGImageSourceCreateWithData(sent.bytes as CFData, nil))
        let properties = try properties(source)
        let width = try XCTUnwrap(properties[kCGImagePropertyPixelWidth] as? Int)
        let height = try XCTUnwrap(properties[kCGImagePropertyPixelHeight] as? Int)
        XCTAssertLessThan(width, height)
        XCTAssertLessThanOrEqual(height, NiruxCloud.Picture.maxSide)
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        XCTAssertNil((properties[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal])
        XCTAssertNil((properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel])
    }
}
