#if os(macOS)
import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import esc_chatmail

@MainActor
final class MacDraftAttachmentImportTests: XCTestCase {
    func testProcessImage_overLimitPhotoWithOrientation6_comesOutUprightWithinTheLimit() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try XCTUnwrap(CGContext(data: nil, width: 4400, height: 3300, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(NSColor.red.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 4400, height: 3300))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let prepared = try DraftAttachmentImport.prepareImage(data: data as Data, filename: "photo.jpg", existingByteCount: 0)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(prepared.data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(image.width, 3072)
        XCTAssertEqual(image.height, 4096)
        XCTAssertEqual(prepared.size, CGSize(width: 3072, height: 4096))
    }

    func testProcessImage_overLimitTransparentPNG_isFlattenedOntoWhite() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 4100, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.clear(CGRect(x: 0, y: 0, width: 4100, height: 20))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let output = try XCTUnwrap(ImageProcessor.processImage(data: data as Data).processed)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(output as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixel = [UInt8](repeating: 0, count: 4)
        let sample = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        sample.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThanOrEqual(pixel[0], 250)
        XCTAssertGreaterThanOrEqual(pixel[1], 250)
        XCTAssertGreaterThanOrEqual(pixel[2], 250)
        XCTAssertEqual(pixel[3], 255)
    }
}
#endif
