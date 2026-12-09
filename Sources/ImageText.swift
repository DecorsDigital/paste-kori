import Foundation
import CoreGraphics
import ImageIO

enum ImageText {
    static func recognize(at url: URL, bundle: Bundle = .main) throws -> String {
        guard let raster = try raster(at: url) else { return "" }
        let runner = bundle.bundleURL.appendingPathComponent("Contents/Helpers/tesseract")
        guard let data = bundle.resourceURL?.appendingPathComponent("OCR/tessdata"),
              FileManager.default.isExecutableFile(atPath: runner.path),
              FileManager.default.fileExists(atPath: data.appendingPathComponent("ben.traineddata").path),
              FileManager.default.fileExists(atPath: data.appendingPathComponent("eng.traineddata").path) else {
            throw NSError(domain: "PasteKori.OCR", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Bengali OCR resources are missing. Reinstall Paste Kori."])
        }

        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pgm")
        defer { try? FileManager.default.removeItem(at: input) }
        try raster.write(to: input, options: .atomic)

        let process = Process()
        process.executableURL = runner
        process.arguments = [input.path, "stdout", "--tessdata-dir", data.path, "-l", "eng+ben",
            "--oem", "1", "--psm", "11", "--dpi", "300"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let recognized = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw NSError(domain: "PasteKori.OCR", code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Text recognition could not finish. Try again with a clear screenshot."])
        }
        return String(decoding: recognized, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .precomposedStringWithCanonicalMapping
    }

    private static func raster(at url: URL) throws -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 4096
              ] as [CFString: Any] as CFDictionary) else { return nil }
        let longest = max(image.width, image.height)
        let scale = min(2, 4096.0 / Double(longest))
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = context.data else { throw CocoaError(.fileReadUnknown) }

        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(frame)
        context.interpolationQuality = .high
        context.draw(image, in: frame)

        let rowBytes = context.bytesPerRow
        let pixels = bytes.assumingMemoryBound(to: UInt8.self)
        var brightness = 0
        var samples = 0
        for row in stride(from: 0, to: height, by: 16) {
            for column in stride(from: 0, to: width, by: 16) {
                brightness += Int(pixels[row * rowBytes + column])
                samples += 1
            }
        }
        let invert = brightness < samples * 117
        var data = Data("P5\n\(width) \(height)\n255\n".utf8)
        data.reserveCapacity(data.count + width * height)
        for row in 0..<height {
            let line = pixels.advanced(by: row * rowBytes)
            if invert {
                for column in 0..<width { line[column] = 255 - line[column] }
            }
            data.append(line, count: width)
        }
        return data
    }
}
