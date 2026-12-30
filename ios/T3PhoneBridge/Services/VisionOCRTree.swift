import CoreGraphics
import Foundation
import ImageIO
import Vision

/// On-device Vision OCR fallback and XML depth limiter for `GET /source`.
/// Used when XCTest's accessibility snapshot times out (e.g., Safari / WebKit PWAs)
/// or when `?mode=ocr` is explicitly requested.
enum VisionOCRTree {
    private static let ocrQueue = DispatchQueue(label: "dev.t3bridge.vision-ocr", qos: .userInitiated)

    struct RecognizedItem: Sendable {
        let text: String
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    static func xmlEscaped(_ string: String) -> String {
        var out = String()
        out.reserveCapacity(string.count + 8)
        for scalar in string.unicodeScalars {
            switch scalar {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            case "\t", "\n", "\r": out.unicodeScalars.append(scalar)
            default:
                if scalar.value >= 0x20 {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    /// Recognizes text on `imageData` (PNG or JPEG) and emits a valid WDA-compatible XML tree
    /// in exact top-left UIKit point coordinates.
    static func buildXML(
        from imageData: Data,
        screenPoints: CGSize,
        maxItems: Int = 200
    ) async throws -> String {
        let clampedMax = max(1, min(maxItems, 500))
        let items = try await recognizeText(
            from: imageData,
            screenPoints: screenPoints,
            maxItems: clampedMax
        )
        return formatXML(items: items, screenPoints: screenPoints)
    }

    /// Recognizes text on `imageData` (PNG or JPEG) and emits compact `/elements`-schema dictionaries
    /// (`r`, `t`, `l`, `c`, `b`) in exact top-left UIKit point coordinates.
    static func buildElements(
        from imageData: Data,
        screenPoints: CGSize,
        maxItems: Int = 120
    ) async throws -> [[String: Any]] {
        let clampedMax = max(1, min(maxItems, 400))
        let items = try await recognizeText(
            from: imageData,
            screenPoints: screenPoints,
            maxItems: clampedMax
        )
        return formatElements(items: items)
    }

    static func formatElements(items: [RecognizedItem]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        out.reserveCapacity(items.count)
        var seen: Set<String> = []
        for item in items {
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let label = trimmed.count > 80 ? String(trimmed.prefix(80)) : trimmed
            let rx = Int(max(0, item.x.rounded()))
            let ry = Int(max(0, item.y.rounded()))
            let rw = Int(max(1, item.width.rounded()))
            let rh = Int(max(1, item.height.rounded()))
            let key = "\(rx),\(ry),\(rw),\(rh)|\(label)"
            guard seen.insert(key).inserted else { continue }
            let ref = "e\(out.count + 1)"
            out.append([
                "r": ref,
                "t": "Txt",
                "l": label,
                "c": [rx + rw / 2, ry + rh / 2],
                "b": [rx, ry, rw, rh]
            ])
        }
        return out
    }

    static func formatXML(items: [RecognizedItem], screenPoints: CGSize) -> String {
        let w = Int(max(0, screenPoints.width.rounded()))
        let h = Int(max(0, screenPoints.height.rounded()))
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        xml += "<XCUIElementTypeApplication name=\"VisionOCRFallback\" label=\"VisionOCRFallback\" value=\"\" x=\"0\" y=\"0\" width=\"\(w)\" height=\"\(h)\" enabled=\"true\" visible=\"true\""
        if items.isEmpty {
            xml += "/>\n"
            return xml
        }
        xml += ">\n"
        for item in items {
            let escaped = xmlEscaped(item.text)
            let rx = Int(max(0, item.x.rounded()))
            let ry = Int(max(0, item.y.rounded()))
            let rw = Int(max(1, item.width.rounded()))
            let rh = Int(max(1, item.height.rounded()))
            xml += "  <XCUIElementTypeStaticText name=\"\" label=\"\(escaped)\" value=\"\(escaped)\" x=\"\(rx)\" y=\"\(ry)\" width=\"\(rw)\" height=\"\(rh)\" enabled=\"true\" visible=\"true\"/>\n"
        }
        xml += "</XCUIElementTypeApplication>\n"
        return xml
    }

    private static func recognizeText(
        from imageData: Data,
        screenPoints: CGSize,
        maxItems: Int
    ) async throws -> [RecognizedItem] {
        try await withCheckedThrowingContinuation { continuation in
            ocrQueue.async {
                do {
                    guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
                          let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                        throw InProcessWDAError(message: "VisionOCR: unable to decode screen image")
                    }

                    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                    let rawOrientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value
                    let orientation = rawOrientation.flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up

                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .fast
                    request.usesLanguageCorrection = false
                    request.minimumTextHeight = 0.01

                    let handler = VNImageRequestHandler(
                        cgImage: cgImage,
                        orientation: orientation,
                        options: [:]
                    )
                    try handler.perform([request])

                    let observations = request.results ?? []
                    let ptsW = max(1.0, Double(screenPoints.width))
                    let ptsH = max(1.0, Double(screenPoints.height))

                    var items: [RecognizedItem] = []
                    items.reserveCapacity(min(observations.count, maxItems))

                    for obs in observations {
                        guard let candidate = obs.topCandidates(1).first else { continue }
                        let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { continue }

                        // Vision boundingBox uses normalized bottom-left origin; convert to top-left points.
                        let box = obs.boundingBox
                        let x = max(0.0, min(ptsW, Double(box.origin.x) * ptsW))
                        let y = max(0.0, min(ptsH, (1.0 - Double(box.origin.y) - Double(box.size.height)) * ptsH))
                        let width = max(1.0, min(ptsW - x, Double(box.size.width) * ptsW))
                        let height = max(1.0, min(ptsH - y, Double(box.size.height) * ptsH))

                        items.append(RecognizedItem(
                            text: trimmed,
                            x: x,
                            y: y,
                            width: width,
                            height: height
                        ))
                    }

                    // Sort in reading order: 12pt vertical bands, then left-to-right.
                    items.sort { lhs, rhs in
                        let lRow = Int((lhs.y / 12.0).rounded())
                        let rRow = Int((rhs.y / 12.0).rounded())
                        if lRow != rRow { return lRow < rRow }
                        return lhs.x < rhs.x
                    }

                    if items.count > maxItems {
                        items = Array(items.prefix(maxItems))
                    }
                    continuation.resume(returning: items)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Bounds an existing WDA XML hierarchy to at most `maxDepth` nesting levels (root = depth 0).
    /// Returns the original XML unchanged if parsing fails.
    static func pruneXMLDepth(_ xml: String, maxDepth: Int) -> String {
        guard maxDepth >= 0, let data = xml.data(using: .utf8) else {
            return xml
        }
        let delegate = DepthLimitingXMLDelegate(maxDepth: maxDepth)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), !delegate.output.isEmpty else {
            return xml
        }
        return delegate.output
    }

    private final class DepthLimitingXMLDelegate: NSObject, XMLParserDelegate {
        private let maxDepth: Int
        private var currentDepth = -1
        private var openTags: [(name: String, opened: Bool)] = []
        var output = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"

        init(maxDepth: Int) {
            self.maxDepth = maxDepth
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let nextDepth = currentDepth + 1
            if nextDepth > maxDepth {
                currentDepth = nextDepth
                return
            }

            if let lastIdx = openTags.indices.last, !openTags[lastIdx].opened {
                output.append(">\n")
                openTags[lastIdx].opened = true
            }

            currentDepth = nextDepth
            let indent = String(repeating: "  ", count: currentDepth)
            output.append(indent)
            output.append("<")
            output.append(elementName)
            for (k, v) in attributeDict.sorted(by: { $0.key < $1.key }) {
                output.append(" \(k)=\"\(VisionOCRTree.xmlEscaped(v))\"")
            }
            openTags.append((name: elementName, opened: false))
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            defer { currentDepth -= 1 }
            guard currentDepth <= maxDepth, let last = openTags.popLast() else {
                return
            }
            if last.opened {
                let indent = String(repeating: "  ", count: currentDepth)
                output.append("\(indent)</\(last.name)>\n")
            } else {
                output.append("/>\n")
            }
        }
    }
}
