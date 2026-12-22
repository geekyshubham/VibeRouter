import Foundation
import PDFKit

/// Kiro takes text and images only, so a document's text is sent in its place.
enum KiroDocument {
    struct Unreadable: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// A small PDF can hold far more text than Kiro takes, so reading stops at the request limit.
    private static let maxEncodedBytes = 40_000_000
    private static let tooLong = Unreadable("The attached document is too long for Kiro. Attach only the pages you need.")

    static func text(of pdf: PDFDocument, maxBytes: Int = KiroDirectProvider.maxRequestBytes) throws -> String {
        var pages: [String] = []
        var bytes = 0
        for index in 0..<pdf.pageCount {
            try autoreleasepool {
                let page = pdf.page(at: index)?.string ?? ""
                bytes += page.utf8.count
                guard bytes <= maxBytes else { throw tooLong }
                pages.append(page)
            }
        }
        return pages.joined(separator: "\n")
    }

    static func text(_ block: [String: Any]) throws -> String {
        let source = block["source"] as? [String: Any] ?? [:]
        let body: String
        switch source["type"] as? String {
        case "text":
            body = source["data"] as? String ?? ""
        case "content":
            body = KiroDirectProvider.systemPrompt(from: source["content"])
        case "base64":
            let mime = (source["media_type"] as? String ?? "").lowercased()
            let encoded = source["data"] as? String ?? ""
            guard encoded.utf8.count <= maxEncodedBytes else { throw tooLong }
            guard let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
                throw Unreadable("The attached document is damaged. Attach it again.")
            }
            if mime == "application/pdf" {
                guard let pdf = PDFDocument(data: data), !pdf.isLocked else {
                    throw Unreadable("The attached PDF is damaged or protected by a password. Attach an unlocked copy.")
                }
                body = try text(of: pdf)
            } else if mime.hasPrefix("text/"), let text = String(data: data, encoding: .utf8) {
                body = text
            } else {
                throw Unreadable("Kiro cannot read this type of document. Attach a PDF or plain text.")
            }
        default:
            throw Unreadable("Kiro cannot open linked documents. Attach the PDF or its text instead.")
        }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Unreadable("The attached document has no readable text, so it may be a scan. Attach its pages as images instead.")
        }
        guard body.utf8.count <= KiroDirectProvider.maxRequestBytes else { throw tooLong }
        let title = block["title"] as? String ?? ""
        return "[Attached document\(title.isEmpty ? "" : ": \(title)")]\n\(body)\n[End of document]"
    }
}
