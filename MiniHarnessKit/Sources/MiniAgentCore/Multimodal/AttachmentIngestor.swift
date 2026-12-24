import CryptoKit
import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

// MARK: - Image Normalization Profiles

/// Deterministic image normalization profile controlling cache keys and wire dimensions/quality.
public struct ImageNormalizationProfile: Sendable, Codable, Equatable, Hashable {
    public let profileKey: String
    public let maxDimension: Int
    public let maxOutputBytes: Int
    public let jpegQuality: Double
    public let maxPNGAlphaBytes: Int

    public init(
        profileKey: String,
        maxDimension: Int,
        maxOutputBytes: Int,
        jpegQuality: Double,
        maxPNGAlphaBytes: Int
    ) {
        self.profileKey = profileKey
        self.maxDimension = max(256, maxDimension)
        self.maxOutputBytes = max(64_000, maxOutputBytes)
        self.jpegQuality = min(max(0.35, jpegQuality), 0.95)
        self.maxPNGAlphaBytes = max(64_000, maxPNGAlphaBytes)
    }

    /// Standard high-clarity profile matching Anthropic's 1568px optimal visual tile ceiling
    /// and staying well below multi-image API dimension limits.
    public static let standard = ImageNormalizationProfile(
        profileKey: "img_1568_q82",
        maxDimension: 1_568,
        maxOutputBytes: 3_500_000,
        jpegQuality: 0.82,
        maxPNGAlphaBytes: 1_500_000
    )

    /// Compact fallback profile used when cumulative request media bytes approach the HTTP payload ceiling.
    public static let compact = ImageNormalizationProfile(
        profileKey: "img_1024_q65",
        maxDimension: 1_024,
        maxOutputBytes: 1_200_000,
        jpegQuality: 0.65,
        maxPNGAlphaBytes: 512_000
    )
}

/// Output of PDF inspection / extraction / optional rasterization.
public struct PreparedPDFContent: Sendable, Codable, Equatable, Hashable {
    public let pageCount: Int
    public let extractedText: String
    public let isLikelyScanned: Bool
    public let rasterizedPages: [LLMImageContent]

    public init(
        pageCount: Int,
        extractedText: String,
        isLikelyScanned: Bool,
        rasterizedPages: [LLMImageContent] = []
    ) {
        self.pageCount = pageCount
        self.extractedText = extractedText
        self.isLikelyScanned = isLikelyScanned
        self.rasterizedPages = rasterizedPages
    }
}

public enum AttachmentIngestorError: Error, Sendable, Equatable, LocalizedError {
    case unsupportedImageData
    case imageEncodingFailed
    case invalidPDFData

    public var errorDescription: String? {
        switch self {
        case .unsupportedImageData:
            return "Unable to decode image payload."
        case .imageEncodingFailed:
            return "Failed to encode normalized image payload."
        case .invalidPDFData:
            return "Unable to parse PDF document."
        }
    }
}

// MARK: - AttachmentIngestor (Pure-Swift + Apple Media Frameworks, Zero UIKit)

/// Authoritative MIME sniffer, SHA-256 hasher, ImageIO streaming normalizer, and PDF extractor.
public enum AttachmentIngestor {
    /// Maximum file size allowed for chat attachment ingestion (32 MiB, aligned with FileBrowser).
    public static let maxIngestFileBytes: Int64 = 32 * 1_024 * 1_024
    /// Maximum image bytes accepted for wire materialization (20 MiB raw input before downsampling).
    public static let maxVisionInputBytes: Int = 20 * 1_024 * 1_024
    /// Maximum PDF bytes accepted for native inline base64 encoding.
    public static let maxNativeInlinePDFBytes: Int = 10 * 1_024 * 1_024
    /// Maximum PDF pages scanned for text fallback.
    public static let maxPDFExtractedPages: Int = 24
    /// Maximum UTF-8 bytes kept in extracted PDF fallback text.
    public static let maxPDFExtractedTextBytes: Int = 48 * 1_024
    /// Maximum scanned PDF pages rasterized into images when native PDF is unsupported.
    public static let maxScannedPDFRasterPages: Int = 4

    // MARK: - Hashing

    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Streams file bytes in 256 KiB chunks to compute SHA-256 without loading huge files into RAM.
    public static func sha256Hex(ofFileAt url: URL) throws -> (sha256: String, byteCount: Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: 256 * 1_024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    // MARK: - Authoritative Inspection

    /// Inspects in-memory file bytes to construct an authoritative `AttachmentDescriptor`
    /// (magic-byte MIME sniffing, SHA-256, oriented image pixel dimensions, and PDF page count).
    public static func inspect(
        data: Data,
        path: String,
        filename: String? = nil
    ) -> AttachmentDescriptor {
        let resolvedName = filename ?? AttachmentDescriptor.extractFilename(from: path)
        let (mime, kind) = detectMimeAndKind(headBytes: data.prefix(64), filename: resolvedName, fullData: data)
        let sha = sha256Hex(of: data)

        var width: Int?
        var height: Int?
        var pages: Int?

        if kind == .image {
            if let dims = imageDimensions(from: data) {
                width = dims.width
                height = dims.height
            }
        } else if kind == .pdf {
            pages = pdfPageCount(from: data)
        }

        return AttachmentDescriptor(
            path: path,
            filename: resolvedName,
            mimeType: mime,
            kind: kind,
            byteCount: Int64(data.count),
            sha256: sha,
            pixelWidth: width,
            pixelHeight: height,
            pageCount: pages
        )
    }

    /// Inspects a file on disk using streaming SHA-256 and header-only metadata reads
    /// (zero full-bitmap decode, O(1) memory footprint).
    public static func inspectFile(
        at url: URL,
        logicalPath: String,
        filename: String? = nil
    ) throws -> AttachmentDescriptor {
        let resolvedName = filename ?? AttachmentDescriptor.extractFilename(from: logicalPath)
        let (sha, byteCount) = try sha256Hex(ofFileAt: url)

        let headHandle = try FileHandle(forReadingFrom: url)
        let head = (try? headHandle.read(upToCount: 4_096)) ?? Data()
        try? headHandle.close()

        let (mime, kind) = detectMimeAndKind(headBytes: head.prefix(64), filename: resolvedName, sampleForText: head)

        var width: Int?
        var height: Int?
        var pages: Int?

        if kind == .image {
            if let dims = imageDimensions(fromFileAt: url) {
                width = dims.width
                height = dims.height
            }
        } else if kind == .pdf {
            pages = pdfPageCount(fromFileAt: url)
        }

        return AttachmentDescriptor(
            path: logicalPath,
            filename: resolvedName,
            mimeType: mime,
            kind: kind,
            byteCount: byteCount,
            sha256: sha,
            pixelWidth: width,
            pixelHeight: height,
            pageCount: pages
        )
    }

    // MARK: - Magic-Byte + Extension Classification

    public static func sniffMagicMimeAndKind(_ bytes: Data) -> (mimeType: String, kind: AttachmentKind)? {
        let b = Array(bytes.prefix(32))
        guard b.count >= 4 else { return nil }

        // PNG: 89 50 4E 47 0D 0A 1A 0A
        if b.count >= 8,
           b[0] == 0x89, b[1] == 0x50, b[2] == 0x4E, b[3] == 0x47,
           b[4] == 0x0D, b[5] == 0x0A, b[6] == 0x1A, b[7] == 0x0A {
            return ("image/png", .image)
        }

        // JPEG: FF D8 FF
        if b[0] == 0xFF, b[1] == 0xD8, b[2] == 0xFF {
            return ("image/jpeg", .image)
        }

        // GIF87a / GIF89a
        if b.count >= 6,
           b[0] == 0x47, b[1] == 0x49, b[2] == 0x46, b[3] == 0x38,
           (b[4] == 0x37 || b[4] == 0x39), b[5] == 0x61 {
            return ("image/gif", .image)
        }

        // WebP: RIFF....WEBP
        if b.count >= 12,
           b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
           b[8] == 0x57, b[9] == 0x45, b[10] == 0x42, b[11] == 0x50 {
            return ("image/webp", .image)
        }

        // PDF: %PDF-
        if b.count >= 5,
           b[0] == 0x25, b[1] == 0x50, b[2] == 0x44, b[3] == 0x46, b[4] == 0x2D {
            return ("application/pdf", .pdf)
        }

        // ISO Base Media File Format (HEIC/HEIF/AVIF/MP4/MOV): ....ftyp<brand>
        if b.count >= 12,
           b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 {
            let brand = String(bytes: b[8..<12], encoding: .ascii)?.lowercased() ?? ""
            if ["heic", "heix", "hevc", "hevx", "mif1", "msf1", "heif"].contains(brand) {
                return ("image/heic", .image)
            }
            if brand == "avif" || brand == "avis" {
                return ("image/avif", .image)
            }
        }

        // BMP: BM
        if b[0] == 0x42, b[1] == 0x4D {
            return ("image/bmp", .image)
        }

        // TIFF: II*\0 or MM\0*
        if (b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0x00) ||
           (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0x00 && b[3] == 0x2A) {
            return ("image/tiff", .image)
        }

        return nil
    }

    public static func classifyByFilename(_ filename: String) -> (mimeType: String, kind: AttachmentKind) {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        switch ext {
        case "png": return ("image/png", .image)
        case "jpg", "jpeg": return ("image/jpeg", .image)
        case "gif": return ("image/gif", .image)
        case "webp": return ("image/webp", .image)
        case "heic": return ("image/heic", .image)
        case "heif": return ("image/heif", .image)
        case "bmp": return ("image/bmp", .image)
        case "tif", "tiff": return ("image/tiff", .image)
        case "pdf": return ("application/pdf", .pdf)
        case "mp3": return ("audio/mpeg", .audio)
        case "m4a": return ("audio/mp4", .audio)
        case "wav": return ("audio/wav", .audio)
        case "ogg", "opus": return ("audio/ogg", .audio)
        case "flac": return ("audio/flac", .audio)
        case "mp4", "m4v": return ("video/mp4", .video)
        case "mov": return ("video/quicktime", .video)
        case "webm": return ("video/webm", .video)
        case "md", "markdown": return ("text/markdown", .text)
        case "json", "jsonl": return ("application/json", .text)
        case "yaml", "yml": return ("text/yaml", .text)
        case "xml", "plist", "svg": return ("application/xml", .text)
        case "html", "htm": return ("text/html", .text)
        case "css": return ("text/css", .text)
        case "csv": return ("text/csv", .text)
        case "txt", "log", "env", "ini", "toml", "conf", "cfg", "sql", "graphql", "proto",
             "swift", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "rs", "go", "c", "h",
             "cpp", "cc", "hpp", "m", "mm", "java", "kt", "rb", "php", "sh", "bash", "zsh",
             "dockerfile", "makefile", "gitignore", "diff", "patch", "tex":
            return ("text/plain", .text)
        default:
            let lower = filename.lowercased()
            if ["dockerfile", "makefile", "readme", "license", "gemfile", "podfile", "rakefile"].contains(lower) {
                return ("text/plain", .text)
            }
            return ("application/octet-stream", .binary)
        }
    }

    private static func detectMimeAndKind(
        headBytes: Data,
        filename: String,
        fullData: Data? = nil,
        sampleForText: Data? = nil
    ) -> (mimeType: String, kind: AttachmentKind) {
        if let sniffed = sniffMagicMimeAndKind(headBytes) {
            return sniffed
        }
        let byExt = classifyByFilename(filename)
        if byExt.kind != .binary {
            return byExt
        }
        // Fallback: sniff UTF-8 text when extension is unknown or absent.
        let sample = sampleForText ?? fullData?.prefix(4_096) ?? headBytes
        if !sample.isEmpty,
           !sample.contains(0x00),
           String(data: sample, encoding: .utf8) != nil {
            return ("text/plain", .text)
        }
        return byExt
    }

    /// Returns true if bytes decode as a supported raster image format (via magic bytes + ImageIO probe).
    public static func isSupportedImageData(_ data: Data, filename: String) -> Bool {
        if let sniffed = sniffMagicMimeAndKind(data), sniffed.kind == .image {
            return true
        }
        let byExt = classifyByFilename(filename)
        guard byExt.kind == .image else { return false }
        return imageDimensions(from: data) != nil
    }

    // MARK: - Header-Only Image Dimensions (Oriented)

    public static func imageDimensions(from data: Data) -> (width: Int, height: Int)? {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return orientedImageDimensions(from: source)
        #else
        return nil
        #endif
    }

    public static func imageDimensions(fromFileAt url: URL) -> (width: Int, height: Int)? {
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return orientedImageDimensions(from: source)
        #else
        return nil
        #endif
    }

    #if canImport(ImageIO)
    private static func orientedImageDimensions(from source: CGImageSource) -> (width: Int, height: Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawW = props[kCGImagePropertyPixelWidth] as? Int,
              let rawH = props[kCGImagePropertyPixelHeight] as? Int,
              rawW > 0, rawH > 0 else {
            return nil
        }
        // EXIF orientations 5..8 swap width and height.
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        if (5...8).contains(orientation) {
            return (rawH, rawW)
        }
        return (rawW, rawH)
    }
    #endif

    // MARK: - Streaming Image Normalization (ImageIO + CoreGraphics sRGB)

    /// Downsamples & transcodes an image into a provider-universal sRGB JPEG or PNG
    /// with EXIF orientation baked in, bounded by `profile.maxDimension` and `profile.maxOutputBytes`.
    public static func normalizeImage(
        from data: Data,
        profile: ImageNormalizationProfile = .standard,
        sourcePath: String? = nil
    ) throws -> LLMImageContent {
        #if canImport(ImageIO) && canImport(CoreGraphics)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw AttachmentIngestorError.unsupportedImageData
        }
        return try normalizeImage(source: source, profile: profile, sourcePath: sourcePath)
        #else
        throw AttachmentIngestorError.unsupportedImageData
        #endif
    }

    /// Streaming URL-based variant avoiding an extra copy of full-resolution bytes into memory.
    public static func normalizeImage(
        fromFileAt url: URL,
        profile: ImageNormalizationProfile = .standard,
        sourcePath: String? = nil
    ) throws -> LLMImageContent {
        #if canImport(ImageIO) && canImport(CoreGraphics)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw AttachmentIngestorError.unsupportedImageData
        }
        return try normalizeImage(source: source, profile: profile, sourcePath: sourcePath)
        #else
        throw AttachmentIngestorError.unsupportedImageData
        #endif
    }

    #if canImport(ImageIO) && canImport(CoreGraphics)
    private static func normalizeImage(
        source: CGImageSource,
        profile: ImageNormalizationProfile,
        sourcePath: String?
    ) throws -> LLMImageContent {
        // Attempt progressive downscaling / JPEG quality steps if encoded payload exceeds maxOutputBytes.
        let dimSteps: [Int] = {
            var list = [profile.maxDimension]
            if profile.maxDimension > 1_280 { list.append(1_280) }
            if profile.maxDimension > 1_024 { list.append(1_024) }
            if profile.maxDimension > 768 { list.append(768) }
            return list
        }()

        let qualitySteps: [Double] = [
            profile.jpegQuality,
            min(profile.jpegQuality, 0.72),
            min(profile.jpegQuality, 0.60),
            0.48,
        ]

        let sourceDims = orientedImageDimensions(from: source)

        for (stepIndex, maxDim) in dimSteps.enumerated() {
            let effectiveMaxDim: Int
            if let sourceDims {
                effectiveMaxDim = min(maxDim, max(sourceDims.width, sourceDims.height))
            } else {
                effectiveMaxDim = maxDim
            }

            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, effectiveMaxDim),
            ]
            guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw AttachmentIngestorError.unsupportedImageData
            }

            let hasAlpha = imageHasAlpha(thumb)

            // Preserve PNG for small images with genuine transparency on the first pass.
            if stepIndex == 0, hasAlpha,
               let srgbAlpha = renderToSRGB(thumb, preserveAlpha: true),
               let pngData = encodeCGImage(srgbAlpha, typeIdentifier: pngUTTypeIdentifier, quality: nil),
               pngData.count <= min(profile.maxPNGAlphaBytes, profile.maxOutputBytes) {
                return LLMImageContent(
                    mimeType: "image/png",
                    dataBase64: pngData.base64EncodedString(),
                    width: srgbAlpha.width,
                    height: srgbAlpha.height,
                    sourcePath: sourcePath
                )
            }

            // Otherwise encode deterministic sRGB JPEG (compositing any alpha over white).
            let jpegCandidate = renderToSRGB(thumb, preserveAlpha: false) ?? thumb
            for quality in qualitySteps {
                if let jpegData = encodeCGImage(jpegCandidate, typeIdentifier: jpegUTTypeIdentifier, quality: quality),
                   jpegData.count <= profile.maxOutputBytes {
                    return LLMImageContent(
                        mimeType: "image/jpeg",
                        dataBase64: jpegData.base64EncodedString(),
                        width: jpegCandidate.width,
                        height: jpegCandidate.height,
                        sourcePath: sourcePath
                    )
                }
            }
        }

        // Last-resort smallest JPEG encode so callers get a bounded payload rather than crashing.
        let fallbackOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 640,
        ]
        guard let fallbackThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, fallbackOptions as CFDictionary) else {
            throw AttachmentIngestorError.unsupportedImageData
        }
        let srgb = renderToSRGB(fallbackThumb, preserveAlpha: false) ?? fallbackThumb
        guard let jpegData = encodeCGImage(srgb, typeIdentifier: jpegUTTypeIdentifier, quality: 0.5) else {
            throw AttachmentIngestorError.imageEncodingFailed
        }
        return LLMImageContent(
            mimeType: "image/jpeg",
            dataBase64: jpegData.base64EncodedString(),
            width: srgb.width,
            height: srgb.height,
            sourcePath: sourcePath
        )
    }

    private static var jpegUTTypeIdentifier: CFString {
        #if canImport(UniformTypeIdentifiers)
        UTType.jpeg.identifier as CFString
        #else
        "public.jpeg" as CFString
        #endif
    }

    private static var pngUTTypeIdentifier: CFString {
        #if canImport(UniformTypeIdentifiers)
        UTType.png.identifier as CFString
        #else
        "public.png" as CFString
        #endif
    }

    private static func imageHasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
            return true
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        @unknown default:
            return false
        }
    }

    private static func renderToSRGB(_ image: CGImage, preserveAlpha: Bool) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        let bitmapInfo: UInt32 = preserveAlpha
            ? CGImageAlphaInfo.premultipliedLast.rawValue
            : CGImageAlphaInfo.noneSkipLast.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if !preserveAlpha {
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(rect)
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    private static func encodeCGImage(
        _ image: CGImage,
        typeIdentifier: CFString,
        quality: Double?
    ) -> Data? {
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, typeIdentifier, 1, nil) else {
            return nil
        }
        var properties: [CFString: Any] = [:]
        if let quality {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(dest, image, properties.isEmpty ? nil : (properties as CFDictionary))
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return mutableData as Data
    }
    #endif

    // MARK: - PDF Metadata, Text Extraction & Scanned Page Rasterization

    public static func pdfPageCount(from data: Data) -> Int? {
        #if canImport(CoreGraphics)
        guard let provider = CGDataProvider(data: data as CFData),
              let doc = CGPDFDocument(provider) else {
            return nil
        }
        return doc.numberOfPages
        #else
        return nil
        #endif
    }

    public static func pdfPageCount(fromFileAt url: URL) -> Int? {
        #if canImport(CoreGraphics)
        guard let doc = CGPDFDocument(url as CFURL) else { return nil }
        return doc.numberOfPages
        #else
        return nil
        #endif
    }

    /// Extracts bounded text from a PDF (and optionally rasterizes the first few pages when scanned
    /// and `rasterizeScannedPages` is requested for providers without native PDF support).
    public static func preparePDF(
        from data: Data,
        sourcePath: String? = nil,
        rasterizeScannedPages: Bool = false,
        rasterProfile: ImageNormalizationProfile = .standard
    ) throws -> PreparedPDFContent {
        #if canImport(PDFKit) && canImport(CoreGraphics) && canImport(ImageIO)
        guard let pdfDoc = PDFDocument(data: data) else {
            throw AttachmentIngestorError.invalidPDFData
        }
        let totalPages = pdfDoc.pageCount
        let inspectedPages = min(totalPages, maxPDFExtractedPages)

        var pageSections: [String] = []
        var totalUsefulChars = 0
        var accumulatedBytes = 0
        var truncated = false

        for idx in 0..<inspectedPages {
            guard let page = pdfDoc.page(at: idx) else { continue }
            let rawText = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawText.isEmpty {
                totalUsefulChars += rawText.count
                let section = "--- Page \(idx + 1) of \(totalPages) ---\n\(rawText)"
                let sectionBytes = section.utf8.count
                if accumulatedBytes + sectionBytes > maxPDFExtractedTextBytes {
                    let remaining = max(0, maxPDFExtractedTextBytes - accumulatedBytes)
                    if remaining > 64 {
                        pageSections.append(truncateUTF8(section, maxBytes: remaining))
                    }
                    truncated = true
                    break
                }
                pageSections.append(section)
                accumulatedBytes += sectionBytes
            }
        }

        if totalPages > inspectedPages {
            truncated = true
        }

        var combinedText = pageSections.joined(separator: "\n\n")
        if truncated && !combinedText.isEmpty {
            combinedText += "\n\n[PDF text truncated after \(inspectedPages) of \(totalPages) pages]"
        }

        // Heuristic: scanned PDFs typically yield fewer than ~40 non-whitespace chars per inspected page.
        let avgCharsPerPage = inspectedPages > 0 ? (totalUsefulChars / inspectedPages) : 0
        let isLikelyScanned = totalPages > 0 && avgCharsPerPage < 40

        var rasterPages: [LLMImageContent] = []
        if isLikelyScanned && rasterizeScannedPages {
            let pagesToRender = min(totalPages, maxScannedPDFRasterPages)
            for idx in 0..<pagesToRender {
                guard let page = pdfDoc.page(at: idx),
                      let cgPage = page.pageRef else { continue }
                if let rendered = renderPDFPageToJPEG(
                    cgPage,
                    maxDimension: rasterProfile.maxDimension,
                    quality: rasterProfile.jpegQuality,
                    sourcePath: sourcePath.map { "\($0)#page=\(idx + 1)" }
                ) {
                    rasterPages.append(rendered)
                }
            }
        }

        return PreparedPDFContent(
            pageCount: totalPages,
            extractedText: combinedText,
            isLikelyScanned: isLikelyScanned,
            rasterizedPages: rasterPages
        )
        #else
        throw AttachmentIngestorError.invalidPDFData
        #endif
    }

    #if canImport(CoreGraphics) && canImport(ImageIO)
    private static func renderPDFPageToJPEG(
        _ page: CGPDFPage,
        maxDimension: Int,
        quality: Double,
        sourcePath: String?
    ) -> LLMImageContent? {
        let mediaBox = page.getBoxRect(.mediaBox)
        guard mediaBox.width > 0, mediaBox.height > 0 else { return nil }

        let rotation = ((page.rotationAngle % 360) + 360) % 360
        let orientedSize = (rotation == 90 || rotation == 270)
            ? CGSize(width: mediaBox.height, height: mediaBox.width)
            : mediaBox.size

        let scale = min(2.0, CGFloat(maxDimension) / max(orientedSize.width, orientedSize.height))
        let width = max(1, Int((orientedSize.width * scale).rounded()))
        let height = max(1, Int((orientedSize.height * scale).rounded()))

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return nil
        }

        let targetRect = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(targetRect)
        ctx.interpolationQuality = .high
        let transform = page.getDrawingTransform(.mediaBox, rect: targetRect, rotate: 0, preserveAspectRatio: true)
        ctx.concatenate(transform)
        ctx.drawPDFPage(page)

        guard let cgImage = ctx.makeImage(),
              let jpegData = encodeCGImage(cgImage, typeIdentifier: jpegUTTypeIdentifier, quality: quality) else {
            return nil
        }
        return LLMImageContent(
            mimeType: "image/jpeg",
            dataBase64: jpegData.base64EncodedString(),
            width: width,
            height: height,
            sourcePath: sourcePath
        )
    }
    #endif

    // MARK: - UTF-8 Safe Truncation

    /// Truncates a string to at most `maxBytes` UTF-8 bytes without splitting multi-byte scalars.
    public static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if text.utf8.count <= maxBytes {
            return text
        }
        var count = 0
        var endIndex = text.startIndex
        for idx in text.indices {
            let next = text.index(after: idx)
            let charBytes = text[idx..<next].utf8.count
            if count + charBytes > maxBytes {
                break
            }
            count += charBytes
            endIndex = next
        }
        return String(text[..<endIndex])
    }
}
