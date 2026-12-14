import Vision
import UIKit
import CoreImage
import CoreML
import Foundation

struct MemoryAnalysis {
    var classification: String
    var smartLabel: String
    var detectedText: [String]
    var dominantColor: UIColor
}

class VisionAnalyzer {
    static let shared = VisionAnalyzer()
    private let ocrMinConfidence: Float = 0.55
    private let ocrFallbackConfidence: Float = 0.28
    private let plateMinConfidence: Float = 0.35
    private static let plateModelLock = NSLock()
    private static var cachedPlateDetectionModel: VNCoreMLModel?
    #if DEBUG
    private static let debugLogQueue = DispatchQueue(label: "recall.vision.debugLogQueue")
    #endif
    
    func analyze(
        imageData: Data,
        debugImageId: String? = nil,
        completion: @escaping (MemoryAnalysis) -> Void
    ) {
        guard let uiImage = UIImage(data: imageData),
              let cgImage = Self.cgImageForVision(from: uiImage) else {
            #if DEBUG
            if let debugImageId {
                print("DEBUG ANALYZE SKIP — decode failed for \(debugImageId)")
            }
            #endif
            completion(
                MemoryAnalysis(
                    classification: "memory",
                    smartLabel: "Memory",
                    detectedText: [],
                    dominantColor: .systemBlue
                )
            )
            return
        }
        
        var classification = "memory"
        var fullImageText: [String] = []
        var fullImageTextWithSizes: [(text: String, size: CGFloat)] = []
        var plateCropTextWithSizes: [(text: String, size: CGFloat)] = []
        var plateDetected = false
        let dominantColor = extractDominantColor(from: uiImage)
        
        let group = DispatchGroup()
        
        group.enter()
        runTextRecognition(on: cgImage, minimumTextHeight: 0.02) { tokens, sizedTokens in
            fullImageText = tokens
            fullImageTextWithSizes = sizedTokens
            group.leave()
        }
        
        group.enter()
        let classifyRequest = VNClassifyImageRequest { request, _ in
            defer { group.leave() }
            guard let observations = request.results as? [VNClassificationObservation] else { return }
            let top = observations.filter { $0.confidence > 0.2 }.prefix(3)
            classification = Self.mapClassification(top.map { $0.identifier })
        }
        
        group.enter()
        detectPlateRegion(in: cgImage) { region in
            guard let region,
                  let crop = Self.cropCGImage(cgImage, visionBoundingBox: region) else {
                group.leave()
                return
            }
            plateDetected = true
            self.runTextRecognition(on: crop, minimumTextHeight: 0.015, plateMode: true) { _, sizedTokens in
                plateCropTextWithSizes = sizedTokens
                group.leave()
            }
        }
        
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([classifyRequest])
        } catch {
            #if DEBUG
            if let debugImageId {
                print("DEBUG ANALYZE ERROR — Vision perform failed for \(debugImageId): \(error)")
            }
            #endif
        }
        
        group.notify(queue: .main) {
            let detectedText = Self.deduplicatedText(
                fullImageText + plateCropTextWithSizes.map(\.text)
            )
            let smartLabel = Self.buildSmartLabel(
                classification: classification,
                detectedText: detectedText,
                fullImageTextWithSizes: fullImageTextWithSizes,
                plateCropTextWithSizes: plateCropTextWithSizes,
                plateDetected: plateDetected
            )
            let inferredFromLabel = Self.inferClassification(fromSmartLabel: smartLabel)
            if inferredFromLabel != "memory" {
                classification = inferredFromLabel
            } else if let inferredFromText = Self.inferClassification(fromText: detectedText) {
                classification = inferredFromText
            }
            #if DEBUG
            if plateDetected {
                let plateTokenCount = plateCropTextWithSizes.count
                print("DEBUG PLATE — crop OCR tokens: \(plateTokenCount) → \(smartLabel)")
            }
            Self.logDebugAnalysis(
                imageId: debugImageId,
                textWithSizes: fullImageTextWithSizes + plateCropTextWithSizes,
                smartLabel: smartLabel,
                classification: classification
            )
            #endif
            let analysis = MemoryAnalysis(
                classification: classification,
                smartLabel: smartLabel,
                detectedText: detectedText,
                dominantColor: dominantColor
            )
            completion(analysis)
        }
    }
    
    // MARK: - Plate detection
    private static func plateDetectionModel() -> VNCoreMLModel? {
        plateModelLock.lock()
        defer { plateModelLock.unlock() }
        if let cachedPlateDetectionModel { return cachedPlateDetectionModel }
        guard let modelURL = Bundle.main.url(forResource: "PlateDetector", withExtension: "mlmodelc") else {
            #if DEBUG
            print("DEBUG PLATE — PlateDetector.mlmodelc not found in app bundle")
            #endif
            return nil
        }
        guard let mlModel = try? MLModel(contentsOf: modelURL),
              let vnModel = try? VNCoreMLModel(for: mlModel) else {
            return nil
        }
        cachedPlateDetectionModel = vnModel
        return vnModel
    }

    private func detectPlateRegion(
        in cgImage: CGImage,
        completion: @escaping (CGRect?) -> Void
    ) {
        guard let model = Self.plateDetectionModel() else {
            completion(nil)
            return
        }

        let request = VNCoreMLRequest(model: model) { request, error in
            #if DEBUG
            if let error {
                print("DEBUG PLATE — detection failed: \(error.localizedDescription)")
            }
            #endif
            guard let observations = request.results as? [VNRecognizedObjectObservation] else {
                completion(nil)
                return
            }
            completion(Self.bestPlateRegion(from: observations, minConfidence: self.plateMinConfidence))
        }
        request.imageCropAndScaleOption = .scaleFill

        DispatchQueue.global(qos: .userInitiated).async {
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                #if DEBUG
                print("DEBUG PLATE — perform failed: \(error.localizedDescription)")
                #endif
                completion(nil)
            }
        }
    }

    private static func bestPlateRegion(
        from observations: [VNRecognizedObjectObservation],
        minConfidence: Float
    ) -> CGRect? {
        let candidates = observations
            .filter { $0.confidence >= minConfidence }
            .sorted {
                regionScore($0.boundingBox, confidence: $0.confidence)
                    > regionScore($1.boundingBox, confidence: $1.confidence)
            }
        guard let primary = candidates.first else { return nil }

        let overlapping = candidates.dropFirst().filter {
            intersectionOverUnion(primary.boundingBox, $0.boundingBox) > 0.25
        }
        guard !overlapping.isEmpty else { return primary.boundingBox }
        return unionBoundingBoxes([primary.boundingBox] + overlapping.map(\.boundingBox))
    }

    private static func regionScore(_ box: CGRect, confidence: Float) -> CGFloat {
        CGFloat(confidence) * box.width * box.height
    }

    private static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let unionArea = (a.width * a.height) + (b.width * b.height) - intersectionArea
        guard unionArea > 0 else { return 0 }
        return intersectionArea / unionArea
    }

    private static func unionBoundingBoxes(_ boxes: [CGRect]) -> CGRect {
        boxes.reduce(.null) { partial, box in
            partial.isNull ? box : partial.union(box)
        }
    }

    private static func cropCGImage(_ image: CGImage, visionBoundingBox: CGRect) -> CGImage? {
        let pixelWidth = CGFloat(image.width)
        let pixelHeight = CGFloat(image.height)
        var rect = CGRect(
            x: visionBoundingBox.minX * pixelWidth,
            y: (1 - visionBoundingBox.maxY) * pixelHeight,
            width: visionBoundingBox.width * pixelWidth,
            height: visionBoundingBox.height * pixelHeight
        )
        let padX = rect.width * 0.06
        let padY = rect.height * 0.06
        rect = rect.insetBy(dx: -padX, dy: -padY)
        rect = rect.intersection(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        guard rect.width > 8, rect.height > 8 else { return nil }
        return image.cropping(to: rect.integral)
    }

    private func runTextRecognition(
        on cgImage: CGImage,
        minimumTextHeight: Float,
        plateMode: Bool = false,
        completion: @escaping ([String], [(text: String, size: CGFloat)]) -> Void
    ) {
        var detectedText: [String] = []
        var textWithSizes: [(text: String, size: CGFloat)] = []

        let request = VNRecognizeTextRequest { request, _ in
            guard let observations = request.results as? [VNRecognizedTextObservation] else {
                completion([], [])
                return
            }
            for observation in observations {
                guard let candidate = self.bestTextCandidate(from: observation, plateMode: plateMode) else { continue }
                let text = Self.normalizeOCRText(candidate.string)
                guard !text.isEmpty else { continue }
                let size = observation.boundingBox.height
                detectedText.append(text)
                textWithSizes.append((text: text, size: size))
            }
            textWithSizes.sort { $0.size > $1.size }
            completion(Self.deduplicatedText(detectedText), textWithSizes)
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = minimumTextHeight
        if plateMode {
            request.recognitionLanguages = ["en-US", "ar"]
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([request])
            } catch {
                completion([], [])
            }
        }
    }

    // MARK: - Smart Label
    private static func buildSmartLabel(
        classification: String,
        detectedText: [String],
        fullImageTextWithSizes: [(text: String, size: CGFloat)],
        plateCropTextWithSizes: [(text: String, size: CGFloat)],
        plateDetected: Bool
    ) -> String {
        // Parking signs and markers always come from the full frame first.
        if let contextLabel = extractParkingContext(from: fullImageTextWithSizes) {
            return contextLabel
        }

        // Plate detector crop gives much cleaner OCR for license plates.
        if !plateCropTextWithSizes.isEmpty,
           let plateLabel = extractPlateContext(from: plateCropTextWithSizes) {
            return plateLabel
        }

        if let plateLabel = extractPlateContext(from: fullImageTextWithSizes) {
            return plateLabel
        }

        let textWithSizes = fullImageTextWithSizes + plateCropTextWithSizes
        let usefulText = prioritizedContextText(
            from: textWithSizes,
            classification: plateDetected ? "parking" : classification
        )
        
        switch classification {
        case "parking":
            return usefulText.first.map { "Parking · \($0)" } ?? "Parking spot"
        case "luggage":
            return "Luggage"
        case "food":
            return usefulText.first.map { "Food · \($0)" } ?? "Food"
        case "shop":
            return usefulText.first.map { "Shop · \($0)" } ?? "Shop"
        case "document":
            return usefulText.first.map { "Note · \($0)" } ?? "Document"
        case "person":
            return "Person"
        case "place":
            return usefulText.first ?? "Place"
        default:
            return usefulText.first ?? "Memory"
        }
    }
    
    // MARK: - Unified Text Context (parking vs plate decision tree)
    private static func extractParkingContext(from textWithSizes: [(text: String, size: CGFloat)]) -> String? {
        let normalizedItems = textWithSizes
            .map { (text: normalizeOCRText($0.text), size: $0.size) }
            .filter { !$0.text.isEmpty }
        guard !normalizedItems.isEmpty else { return nil }

        let parkingStopWords = Set(["ROW", "CENTRAL", "GALLERIA", "STREET", "ROAD", "EXIT", "ENTRANCE", "IKEA"])
        let parkingKeywords = ["LEVEL", "FLOOR", "ZONE", "BASEMENT", "GROUND", "PARKING", "PARK"]
        let emirates = [
            "DUBAI", "ABU DHABI", "SHARJAH", "AJMAN", "RAK", "FUJAIRAH", "UAQ",
            "دبي", "أبوظبي", "الشارقة", "عجمان", "رأس الخيمة", "الفجيرة"
        ]

        func regexMatch(_ text: String, _ pattern: String) -> Bool {
            text.range(of: pattern, options: .regularExpression) != nil
        }

        // Strong deterministic pass: if a parking row marker like P1/B5 is visible, prioritize it.
        let rowMarkers = normalizedItems
            .filter { regexMatch($0.text, "^[PGBL][0-9]{1,3}$") }
            .sorted { $0.size > $1.size }
        let rowSuffixCandidates = normalizedItems
            .filter { item in
                regexMatch(item.text, "^[A-Z]{1,2}$")
                    && !parkingStopWords.contains(item.text)
                    && !emirates.contains(item.text)
            }
            .sorted { $0.size > $1.size }
        if let bestRow = rowMarkers.first {
            if let suffix = rowSuffixCandidates.first,
               suffix.size >= (bestRow.size * 0.35) {
                return "Parking · \(bestRow.text) \(suffix.text)"
            }
            return "Parking · \(bestRow.text)"
        }

        // 1) Parking-first candidates (highest priority)
        var parkingCandidates: [(value: String, score: Double)] = []

        // Handle split marker tokens such as "P1" + "H" from adjacent OCR items.
        if normalizedItems.count >= 2 {
            for i in 0..<(normalizedItems.count - 1) {
                let left = normalizedItems[i]
                let right = normalizedItems[i + 1]
                let leftLooksLikeRow = regexMatch(left.text, "^[PGBL][0-9]{1,3}$")
                let rightLooksLikeSuffix = regexMatch(right.text, "^[A-Z]{1,2}$")
                if leftLooksLikeRow && rightLooksLikeSuffix && !parkingStopWords.contains(right.text) {
                    let combined = "\(left.text) \(right.text)"
                    let score = (Double(left.size) + Double(right.size)) * 100 + 58
                    parkingCandidates.append((value: combined, score: score))
                }
            }
        }

        for item in normalizedItems {
            let text = item.text
            if parkingStopWords.contains(text) { continue }
            var score = Double(item.size) * 100

            if regexMatch(text, "^[PGBL][0-9]{1,3}\\s?[A-Z]{1,2}$") {
                // Examples: P3C, P3 C, B01, G8 A
                score += 60
                let compact = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                parkingCandidates.append((value: compact, score: score))
                continue
            }
            if regexMatch(text, "^[PGBL][0-9]{1,3}$") {
                // Examples: P1, B01, G8
                score += 42
                parkingCandidates.append((value: text, score: score))
                continue
            }
            if regexMatch(text, "^[A-Z][0-9]{1,3}$") || regexMatch(text, "^[0-9]{1,3}[A-Z]$") {
                // Examples: C8, 8C
                score += 34
                parkingCandidates.append((value: text, score: score))
                continue
            }
            if regexMatch(text, "^(LEVEL|L)\\s?[0-9]{1,2}$") {
                // Examples: LEVEL1, L1
                score += 26
                parkingCandidates.append((value: text.replacingOccurrences(of: "LEVEL", with: "L"), score: score))
            }
        }

        if !parkingCandidates.isEmpty {
            let sorted = parkingCandidates.sorted { $0.score > $1.score }
            let primary = sorted[0].value
            if let secondary = sorted.dropFirst().first(where: { $0.value != primary })?.value,
               secondary.count <= 4,
               regexMatch(secondary, "^([A-Z]{1,2}|[0-9]{1,3}[A-Z]?)$") {
                return "Parking · \(primary) \(secondary)"
            }
            return "Parking · \(primary)"
        }

        // 2) Explicit parking keywords fallback
        if let keywordText = normalizedItems.first(where: { item in
            parkingKeywords.contains(where: { item.text.contains($0) })
        })?.text {
            return "Parking · \(keywordText)"
        }

        return nil
    }

    private static func extractPlateContext(
        from textWithSizes: [(text: String, size: CGFloat)]
    ) -> String? {
        let normalizedItems = textWithSizes
            .map { (text: normalizeOCRText($0.text), size: $0.size) }
            .filter { !$0.text.isEmpty }
        guard let parsed = parseUAEPlate(from: normalizedItems) else { return nil }

        var parts: [String] = []
        if let emirate = parsed.emirate { parts.append(emirate) }
        if let letters = parsed.letters { parts.append(letters) }
        parts.append(parsed.number)

        if parsed.emirate == nil, parsed.letters == nil {
            return "Plate · \(parsed.number)"
        }
        return parts.joined(separator: " · ")
    }

    private struct ParsedUAEPlate {
        var emirate: String?
        var letters: String?
        var number: String
    }

    private static let plateNoiseTokens = Set([
        "UAE", "LTD", "LLC", "WWW", "COM", "THE", "AND", "FOR", "CAR", "TAXI"
    ])

    private static let emirateMatchers: [(label: String, patterns: [String])] = [
        ("Abu Dhabi", ["ABU DHABI", "ABUDHABI", "ABU-DHABI", "أبوظبي", "ابوظبي"]),
        ("Dubai", ["DUBAI", "DUBA", "DXB", "دبي"]),
        ("Sharjah", ["SHARJAH", "SHJ", "الشارقة"]),
        ("Ajman", ["AJMAN", "عجمان"]),
        ("RAK", ["RAK", "RAS AL KHAIMAH", "RAS AL KHAIMA", "رأس الخيمة", "راس الخيمة"]),
        ("Fujairah", ["FUJAIRAH", "FUJ", "الفجيرة"]),
        ("UAQ", ["UAQ", "UMM AL QUWAIN", "ام القيوين"])
    ]

    private static func parseUAEPlate(
        from items: [(text: String, size: CGFloat)]
    ) -> ParsedUAEPlate? {
        guard !items.isEmpty else { return nil }

        let emirate = detectEmirate(in: items)
        let ranked = items.sorted { $0.size > $1.size }

        for item in ranked {
            if let parsed = parseCombinedPlateToken(item.text) {
                return ParsedUAEPlate(emirate: emirate ?? parsed.emirate, letters: parsed.letters, number: parsed.number)
            }
        }

        if items.count >= 2 {
            let letters = ranked.filter { isPlateLetterToken($0.text) }
            let numbers = ranked.filter { isPlateNumberToken($0.text) }
            if let letter = letters.first?.text, let number = numbers.first?.text {
                return ParsedUAEPlate(emirate: emirate, letters: letter, number: number)
            }
        }

        if let number = ranked.first(where: { isPlateNumberToken($0.text) })?.text {
            let letters = ranked.first(where: { isPlateLetterToken($0.text) })?.text
            return ParsedUAEPlate(emirate: emirate, letters: letters, number: number)
        }

        return nil
    }

    private static func detectEmirate(in items: [(text: String, size: CGFloat)]) -> String? {
        for item in items {
            let text = item.text
            for matcher in emirateMatchers {
                if matcher.patterns.contains(where: { text.contains($0) || text.localizedCaseInsensitiveContains($0) }) {
                    return matcher.label
                }
            }
        }
        return nil
    }

    private static func parseCombinedPlateToken(_ text: String) -> ParsedUAEPlate? {
        let compact = text.replacingOccurrences(of: " ", with: "")

        if let groups = firstRegexGroups(in: compact, pattern: "^([A-Z]{1,3})([0-9]{3,6})$"),
           groups.count == 2,
           isPlateLetterToken(groups[0]),
           isPlateNumberToken(groups[1]) {
            return ParsedUAEPlate(emirate: nil, letters: groups[0], number: groups[1])
        }

        if let groups = firstRegexGroups(in: text, pattern: "^([A-Z]{1,3})\\s+([0-9]{3,6})$"),
           groups.count == 2,
           isPlateLetterToken(groups[0]),
           isPlateNumberToken(groups[1]) {
            return ParsedUAEPlate(emirate: nil, letters: groups[0], number: groups[1])
        }

        if let groups = firstRegexGroups(in: text, pattern: "^([0-9]{1,2})\\s+([A-Z]{1,3})\\s+([0-9]{3,6})$"),
           groups.count == 3,
           isPlateNumberToken(groups[2]) {
            return ParsedUAEPlate(emirate: nil, letters: groups[1], number: groups[2])
        }

        if isPlateNumberToken(text) {
            return ParsedUAEPlate(emirate: nil, letters: nil, number: text)
        }

        return nil
    }

    private static func firstRegexGroups(in text: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1 else {
            return nil
        }
        var groups: [String] = []
        for index in 1..<match.numberOfRanges {
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            groups.append(String(text[range]))
        }
        return groups
    }

    private static func isPlateLetterToken(_ text: String) -> Bool {
        guard text.range(of: "^[A-Z]{1,3}$", options: .regularExpression) != nil else { return false }
        return !plateNoiseTokens.contains(text)
    }

    private static func isPlateNumberToken(_ text: String) -> Bool {
        text.range(of: "^[0-9]{3,6}$", options: .regularExpression) != nil
    }
    
    // MARK: - Classification mapping
    private static func mapClassification(_ identifiers: [String]) -> String {
        let joined = identifiers.joined(separator: " ").lowercased()
        if joined.contains("car") || joined.contains("vehicle") || joined.contains("automobile") { return "parking" }
        if joined.contains("baggage") || joined.contains("luggage") || joined.contains("suitcase") { return "luggage" }
        if joined.contains("food") || joined.contains("dish") || joined.contains("meal") { return "food" }
        if joined.contains("shop") || joined.contains("store") || joined.contains("retail") { return "shop" }
        if joined.contains("document") || joined.contains("text") || joined.contains("paper") { return "document" }
        if joined.contains("person") || joined.contains("face") { return "person" }
        if joined.contains("building") || joined.contains("architecture") { return "place" }
        return "memory"
    }
    
    private static func inferClassification(fromSmartLabel smartLabel: String) -> String {
        let lower = smartLabel.lowercased()
        if lower.contains("parking") { return "parking" }
        if lower.contains("luggage") { return "luggage" }
        if lower.contains("food") { return "food" }
        if lower.contains("shop") { return "shop" }
        if lower.contains("note") || lower.contains("document") { return "document" }
        if lower.contains("person") { return "person" }
        if lower.contains("place") { return "place" }
        return "memory"
    }
    
    private static func inferClassification(fromText detectedText: [String]) -> String? {
        let joined = detectedText.joined(separator: " ").lowercased()
        let parkingTokens = ["parking", "level", "basement", "zone", "floor", "p", "g", "b"]
        if parkingTokens.contains(where: { joined.contains($0) }) {
            return "parking"
        }
        return nil
    }
    
    private func bestTextCandidate(
        from observation: VNRecognizedTextObservation,
        plateMode: Bool = false
    ) -> VNRecognizedText? {
        let candidates = observation.topCandidates(plateMode ? 5 : 3)
        let minConfidence = plateMode ? Float(0.22) : ocrMinConfidence
        let fallbackConfidence = plateMode ? Float(0.12) : ocrFallbackConfidence

        if let strong = candidates.first(where: { $0.confidence >= minConfidence }) {
            return strong
        }
        if let fallback = candidates.first(where: { $0.confidence >= fallbackConfidence }) {
            return fallback
        }
        guard let top = candidates.first else { return nil }
        let normalized = Self.normalizeOCRText(top.string)
        let hasParkingLikeToken = normalized.range(of: "^[PGBL][0-9]{1,3}(\\s?[A-Z]{1,2})?$", options: .regularExpression) != nil
            || normalized.range(of: "^[A-Z]{1,3}[0-9]{1,6}$", options: .regularExpression) != nil
            || normalized.range(of: "^[A-Z]{1,3}\\s+[0-9]{3,6}$", options: .regularExpression) != nil
        if hasParkingLikeToken { return top }
        if plateMode,
           normalized.range(of: "^[A-Z]{1,3}$", options: .regularExpression) != nil
            || normalized.range(of: "^[0-9]{3,6}$", options: .regularExpression) != nil {
            return top
        }
        return nil
    }
    
    private static func normalizeOCRText(_ raw: String) -> String {
        var normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        normalized = normalized.replacingOccurrences(of: "[^A-Z0-9\\s\\-]", with: "", options: .regularExpression)
        normalized = normalized.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        normalized = normalized.replacingOccurrences(of: "\\s*\\-\\s*", with: "-", options: .regularExpression)
        normalized = normalized.trimmingCharacters(in: .whitespaces)
        return normalized
    }
    
    private static func deduplicatedText(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values {
            if seen.insert(value).inserted {
                result.append(value)
            }
        }
        return result
    }
    
    private static func prioritizedContextText(
        from textWithSizes: [(text: String, size: CGFloat)],
        classification: String
    ) -> [String] {
        let stopPhrases = Set([
            "EXIT", "ENTRANCE", "PARKING", "LEVEL", "FLOOR", "STREET", "ROAD",
            "NO PARKING", "WAY OUT", "LIFT", "STAIRS"
        ])
        
        let ranked = textWithSizes.compactMap { item -> (text: String, score: Double)? in
            let text = item.text.trimmingCharacters(in: .whitespaces)
            guard text.count >= 2, text.count <= 22 else { return nil }
            if stopPhrases.contains(text) { return nil }
            
            let hasDigits = text.rangeOfCharacter(from: .decimalDigits) != nil
            let hasLetters = text.rangeOfCharacter(from: .letters) != nil
            var score = Double(item.size) * 100
            
            if hasDigits && hasLetters { score += 24 }
            if hasDigits && !hasLetters { score += 8 }
            if text.count <= 10 { score += 6 }
            if text.contains("-") { score += 4 }
            
            // Parking/document contexts benefit from compact, code-like tokens.
            if classification == "parking" || classification == "document" {
                if text.range(of: "^[A-Z]{1,3}[0-9]{1,4}$", options: .regularExpression) != nil {
                    score += 20
                }
                if text.range(of: "^[A-Z]{1,3}\\s?[0-9]{1,4}$", options: .regularExpression) != nil {
                    score += 12
                }
                if text.range(of: "^[PGBL][0-9]{1,3}\\s?[A-Z]{1,2}$", options: .regularExpression) != nil {
                    score += 30
                }
                if text.range(of: "^[PGBL][0-9]{1,3}$", options: .regularExpression) != nil {
                    score += 18
                }
            }
            
            return (text, score)
        }
        .sorted { $0.score > $1.score }
        
        return deduplicatedText(ranked.map(\.text)).prefix(2).map { $0 }
    }
    
    // MARK: - Dominant color
    private func extractDominantColor(from image: UIImage) -> UIColor {
        guard let resized = resizeImage(image, to: CGSize(width: 50, height: 50)),
              let cgImage = resized.cgImage else { return .systemBlue }
        
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerPixel = 4
        let bytesPerRow = bytesPerPixel * width
        
        var rawData = [UInt8](repeating: 0, count: height * bytesPerRow)
        guard let context = CGContext(
            data: &rawData,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .systemBlue }
        
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        let pixelCount = CGFloat(width * height)
        
        for i in stride(from: 0, to: rawData.count, by: bytesPerPixel) {
            r += CGFloat(rawData[i]) / 255.0
            g += CGFloat(rawData[i+1]) / 255.0
            b += CGFloat(rawData[i+2]) / 255.0
        }
        
        return UIColor(red: r/pixelCount, green: g/pixelCount, blue: b/pixelCount, alpha: 1)
    }
    
    private func resizeImage(_ image: UIImage, to size: CGSize) -> UIImage? {
        UIGraphicsBeginImageContextWithOptions(size, false, 1.0)
        image.draw(in: CGRect(origin: .zero, size: size))
        let resized = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        return resized
    }

    /// iPhone JPEGs often carry EXIF orientation; raw `cgImage` can be sideways and break Vision OCR.
    private static func cgImageForVision(from image: UIImage) -> CGImage? {
        if image.imageOrientation == .up, let cgImage = image.cgImage {
            return cgImage
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        let normalized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        return normalized.cgImage
    }

    #if DEBUG
    private struct DebugVisionLogEntry: Codable {
        struct OCRItem: Codable {
            let text: String
            let size: Float
        }

        let timestamp: String
        let imageId: String?
        let textWithSizes: [OCRItem]
        let smartLabel: String
        let classification: String
    }

    private static func logDebugAnalysis(
        imageId: String?,
        textWithSizes: [(text: String, size: CGFloat)],
        smartLabel: String,
        classification: String
    ) {
        let entry = DebugVisionLogEntry(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            imageId: imageId,
            textWithSizes: textWithSizes.map {
                .init(text: $0.text, size: Float($0.size))
            },
            smartLabel: smartLabel,
            classification: classification
        )

        debugLogQueue.async {
            let fileManager = FileManager.default
            guard let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
                return
            }
            let logURL = documentsURL.appendingPathComponent("vision_log.json")

            var entries: [DebugVisionLogEntry] = []
            if fileManager.fileExists(atPath: logURL.path),
               let data = try? Data(contentsOf: logURL),
               let decoded = try? JSONDecoder().decode([DebugVisionLogEntry].self, from: data) {
                entries = decoded
            }

            entries.append(entry)
            guard let encoded = try? JSONEncoder().encode(entries) else { return }
            try? encoded.write(to: logURL, options: .atomic)
        }
    }

    static func clearDebugVisionLog() {
        debugLogQueue.sync {
            guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
                return
            }
            let logURL = documentsURL.appendingPathComponent("vision_log.json")
            try? Data("[]".utf8).write(to: logURL, options: .atomic)
        }
        print("DEBUG BATCH — cleared vision_log.json")
    }

    private static func debugBatchImagesDirectory() -> URL? {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let folder = documentsURL.appendingPathComponent("parking_baseline", isDirectory: true)
        return FileManager.default.fileExists(atPath: folder.path) ? folder : nil
    }

    private static func debugBatchImageData(for imageId: String) -> (data: Data, source: String)? {
        let extensions = ["jpg", "JPG", "jpeg", "JPEG"]
        if let folder = debugBatchImagesDirectory() {
            for ext in extensions {
                let url = folder.appendingPathComponent("\(imageId).\(ext)")
                if let data = try? Data(contentsOf: url) {
                    return (data, "Documents/parking_baseline")
                }
            }
        }
        for ext in extensions {
            if let url = Bundle.main.url(forResource: imageId, withExtension: ext),
               let data = try? Data(contentsOf: url) {
                return (data, "bundle")
            }
        }
        return nil
    }

    static func debugBatchPreflight(lastIndex: Int = 84) -> (found: Int, missing: [String]) {
        let imageIds = (1...lastIndex).map { String(format: "park_%03d", $0) }
        var missing: [String] = []
        for imageId in imageIds {
            if debugBatchImageData(for: imageId) == nil {
                missing.append(imageId)
            }
        }
        return (imageIds.count - missing.count, missing)
    }

    static func runDebugBatch(lastIndex: Int = 84) {
        let preflight = debugBatchPreflight(lastIndex: lastIndex)
        print("DEBUG BATCH PREFLIGHT — found \(preflight.found)/\(lastIndex) images on device")
        if !preflight.missing.isEmpty {
            let preview = preflight.missing.prefix(5).joined(separator: ", ")
            let suffix = preflight.missing.count > 5 ? " … +\(preflight.missing.count - 5) more" : ""
            print("DEBUG BATCH PREFLIGHT — missing: \(preview)\(suffix)")
            print("DEBUG BATCH HINT — run ModelExperiment/push_batch_to_device.sh from Mac, or add park_*.jpg to Recall target and rebuild")
        }
        guard preflight.found > 0 else {
            print("DEBUG BATCH ABORT — no batch images found")
            return
        }

        clearDebugVisionLog()

        let imageIds = (1...lastIndex).map { String(format: "park_%03d", $0) }
        let sourceHint = debugBatchImagesDirectory() == nil
            ? "app bundle only"
            : "Documents/parking_baseline (preferred) + bundle fallback"
        print("DEBUG BATCH START — processing \(lastIndex) slots, source: \(sourceHint)")

        func processNext(at index: Int) {
            guard index < imageIds.count else {
                print("DEBUG BATCH COMPLETE — vision_log.json written")
                printHeuristicLabelsDict()
                return
            }

            let imageId = imageIds[index]
            guard let payload = debugBatchImageData(for: imageId) else {
                print("DEBUG BATCH SKIP — missing image for \(imageId)")
                processNext(at: index + 1)
                return
            }
            print("DEBUG BATCH \(index + 1)/\(imageIds.count) — \(imageId) [\(payload.source)]")

            VisionAnalyzer.shared.analyze(imageData: payload.data, debugImageId: imageId) { analysis in
                let tokenCount = analysis.detectedText.count
                if tokenCount == 0 {
                    print("DEBUG BATCH WARN — \(imageId): 0 OCR tokens → \(analysis.smartLabel)")
                } else {
                    print("DEBUG BATCH OK — \(imageId): \(tokenCount) tokens → \(analysis.smartLabel)")
                }
                processNext(at: index + 1)
            }
        }

        processNext(at: 0)
    }

    static func printHeuristicLabelsDict() {
        guard let logURL = debugLogFileURL(),
              let data = try? Data(contentsOf: logURL),
              let entries = try? JSONDecoder().decode([DebugVisionLogEntry].self, from: data) else {
            print("DEBUG BATCH — could not read vision_log.json for HEURISTIC_LABELS")
            return
        }

        var lines: [String] = []
        for entry in entries {
            guard let imageId = entry.imageId else { continue }
            let label = entry.smartLabel.replacingOccurrences(of: "'", with: "\\'")
            lines.append("    '\(imageId)': '\(label)'")
        }
        print("DEBUG HEURISTIC_LABELS — paste into notebook:\nHEURISTIC_LABELS = {\n" + lines.joined(separator: ",\n") + "\n}")
    }

    static func debugLogFileURL() -> URL? {
        let fileManager = FileManager.default
        guard let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let logURL = documentsURL.appendingPathComponent("vision_log.json")
        return fileManager.fileExists(atPath: logURL.path) ? logURL : nil
    }

    /// Simulator-friendly: prints full path in Xcode console for terminal copy.
    static func printDebugLogLocation() {
        guard let url = debugLogFileURL() else {
            print("DEBUG EXPORT — vision_log.json not found (run batch first)")
            return
        }
        let entryCount: Int = {
            guard let data = try? Data(contentsOf: url),
                  let entries = try? JSONDecoder().decode([DebugVisionLogEntry].self, from: data) else {
                return 0
            }
            return entries.count
        }()
        print("DEBUG EXPORT — vision_log.json (\(entryCount) entries)")
        print("DEBUG EXPORT PATH:")
        print(url.path)
        print("DEBUG EXPORT — terminal copy:")
        print("cp \"\(url.path)\" ~/Downloads/vision_log.json")
    }
    #endif
}
