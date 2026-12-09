import Foundation
import Darwin
import ImageIO
import UniformTypeIdentifiers

struct ScreenshotMonitor {
    private struct Version: Equatable {
        let modified: Date
        let size: Int
    }

    private let started: Date
    private var seen: [URL: Version] = [:]

    init(started: Date = .now) { self.started = started }

    static func systemFolder() -> URL {
        if let path = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"),
           !path.isEmpty {
            if let url = URL(string: path), url.isFileURL { return url }
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
    }

    mutating func scan(folder: URL, receive: (URL) throws -> Void) throws {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .creationDateKey,
            .contentModificationDateKey, .fileSizeKey]
        let urls = try FileManager.default.contentsOfDirectory(at: folder,
            includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
        let present = Set(urls)
        seen = seen.filter { present.contains($0.key) }
        let candidates = urls.compactMap { url -> (URL, Version)? in
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true,
                  let info = try? url.resourceValues(forKeys: keys),
                  info.isRegularFile == true, info.isSymbolicLink != true,
                  let modified = info.contentModificationDate, let size = info.fileSize,
                  max(info.creationDate ?? modified, modified) >= started,
                  size > 0 else { return nil }
            let version = Version(modified: modified, size: size)
            guard seen[url] != version, Self.isScreenshot(url),
                  let image = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceGetStatus(image) == .statusComplete else { return nil }
            return (url, version)
        }.sorted { $0.1.modified < $1.1.modified }
        var firstFailure: Error?
        for (url, version) in candidates {
            do {
                try receive(url)
                seen[url] = version
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { throw firstFailure }
    }

    private static func isScreenshot(_ url: URL) -> Bool {
        let attributes = ["com.apple.metadata:kMDItemIsScreenCapture", "com.apple.metadata:kMDItemScreenCaptureType"]
        if attributes.contains(where: { getxattr(url.path, $0, nil, 0, 0, XATTR_NOFOLLOW) > 0 }) { return true }
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        return ["screenshot ", "screen shot ", "screen capture ", "স্ক্রিনশট ", "স্ক্রিন শট "]
            .contains(where: name.hasPrefix)
    }
}
