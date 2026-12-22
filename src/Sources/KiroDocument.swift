import Foundation
import PDFKit

/// Kiro takes text and images only, so a document's text is sent in its place.
enum KiroDocument {
    struct Unreadable: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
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
            guard let data = Data(base64Encoded: source["data"] as? String ?? "", options: .ignoreUnknownCharacters) else {
                throw Unreadable("The attached document is damaged. Attach it again.")
            }
            if mime == "application/pdf" {
                guard let pdf = PDFDocument(data: data), !pdf.isLocked else {
                    throw Unreadable("The attached PDF is damaged or protected by a password. Attach an unlocked copy.")
                }
                body = pdf.string ?? ""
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
        let title = block["title"] as? String ?? ""
        return "[Attached document\(title.isEmpty ? "" : ": \(title)")]\n\(body)\n[End of document]"
    }
}
