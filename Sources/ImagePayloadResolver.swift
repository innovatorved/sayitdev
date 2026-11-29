// ============================================================================
// ImagePayloadResolver.swift — Resolve OpenAI and CLI image inputs to disk URLs
// ============================================================================

import Foundation
import SayItDevCore

/// Refuse HTTP redirects when fetching remote images (prevents SSRF via redirect).
private final class ImageNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct ResolvedImage: Sendable {
    let url: URL
    let isTemporary: Bool

    func cleanup() {
        if isTemporary {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

enum ImagePayloadResolver {
    /// Maximum image payload size (20 MiB).
    static let maxImageBytes = 20 * 1024 * 1024

    /// Resolves an OpenAI-style image_url string (data URI, remote http(s) URL,
    /// or — when `allowLocalFiles` is true — local file path / `file://` URL)
    /// into a local file URL on disk suitable for FoundationModels Attachment.
    static func resolve(urlString: String, allowLocalFiles: Bool = false) async throws -> ResolvedImage {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Data URI: data:image/png;base64,...
        if trimmed.hasPrefix("data:") {
            guard let commaIdx = trimmed.firstIndex(of: ",") else {
                throw SayItDevError.decodingFailure("Malformed data URI for image")
            }
            let meta = String(trimmed[..<commaIdx])
            let base64String = String(trimmed[trimmed.index(after: commaIdx)...])
            guard let data = Data(base64Encoded: base64String, options: [.ignoreUnknownCharacters]) else {
                throw SayItDevError.decodingFailure("Invalid base64 encoding in image data URI")
            }
            guard data.count <= maxImageBytes else {
                throw SayItDevError.decodingFailure("Image payload exceeds \(maxImageBytes / (1024 * 1024)) MiB limit")
            }
            let ext: String
            if meta.contains("image/jpeg") || meta.contains("image/jpg") {
                ext = "jpg"
            } else if meta.contains("image/heic") {
                ext = "heic"
            } else {
                ext = "png"
            }
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("sayitdev-img-\(UUID().uuidString).\(ext)")
            try data.write(to: tempURL)
            return ResolvedImage(url: tempURL, isTemporary: true)
        }

        // 2. http(s) URL — SSRF-protected, no redirects, bounded size
        if let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" {
            let host = url.host ?? ""
            guard ServerSecurity.isAllowedRemoteMCPHost(hostname: host, port: url.port) else {
                throw SayItDevError.decodingFailure("Blocked image host: \(host)")
            }
            let config = URLSessionConfiguration.ephemeral
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            let delegate = ImageNoRedirectDelegate()
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw SayItDevError.decodingFailure("Image fetch failed with HTTP \(http.statusCode)")
            }
            guard !data.isEmpty, data.count <= maxImageBytes else {
                throw SayItDevError.decodingFailure("Image payload empty or exceeds \(maxImageBytes / (1024 * 1024)) MiB limit")
            }
            let rawExt = url.pathExtension.lowercased()
            let ext = ["png", "jpg", "jpeg", "heic", "webp", "gif", "tiff"].contains(rawExt) ? rawExt : "png"
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("sayitdev-img-\(UUID().uuidString).\(ext)")
            try data.write(to: tempURL)
            return ResolvedImage(url: tempURL, isTemporary: true)
        }

        // 3. Local files (CLI only; never permitted from untrusted HTTP clients)
        guard allowLocalFiles else {
            throw SayItDevError.decodingFailure("Local file image paths are not allowed over HTTP")
        }

        if let url = URL(string: trimmed), url.scheme == "file" {
            return ResolvedImage(url: url, isTemporary: false)
        }

        return ResolvedImage(url: URL(fileURLWithPath: trimmed), isTemporary: false)
    }
}
