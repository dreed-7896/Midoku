//
//  TextRecognizer+Analysis.swift
//  Midoku (iOS)
//
//  Created by GameFuzzy on 7/11/26.
//

import UIKit
import Vision

@available(iOS 18.0, *)
extension TextRecognizer {
    func analyze(_ image: UIImage, language: String?, forceLanguage: Bool = false) async {
        guard let cgImage = image.cgImage else { return }
        let recognizedObservations = await recognizeObservations(in: cgImage, language: language, forceLanguage: forceLanguage)
        guard !Task.isCancelled else { return }
        observations = recognizedObservations
        rebuildClusterCache()
    }

    /// Reads text in the given Vision languages (in priority order). With `detect`, Vision may also
    /// pick another language per line; translation uses this to read pages in several languages.
    func analyze(_ image: UIImage, languages: [String], detect: Bool) async {
        guard let cgImage = image.cgImage else { return }
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages.map { Locale.Language(identifier: $0) }
        request.automaticallyDetectsLanguage = detect
        request.usesLanguageCorrection = true
        // Translation groups whole lines, so it skips the per-character boxes the dictionary needs.
        observations = await perform(request, on: cgImage, characterBoxes: false)
    }

    private func recognizeObservations(in cgImage: CGImage, language: String?, forceLanguage: Bool) async -> [OCRObservation] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        let restrictOCRLanguages = forceLanguage || AppSettings.dictionary.restrictOCRLanguages.get()
        if restrictOCRLanguages, let language {
            request.recognitionLanguages = [Locale.Language(identifier: language)]
        }
        request.automaticallyDetectsLanguage = !restrictOCRLanguages
        request.usesLanguageCorrection = true
        return await perform(request, on: cgImage)
    }

    private func perform(_ request: RecognizeTextRequest, on cgImage: CGImage, characterBoxes: Bool = true) async -> [OCRObservation] {

        do {
            let results = try await request.perform(on: cgImage)
            return results.compactMap { observation in
                guard let candidate = observation.topCandidates(1).first else { return nil }
                let characters = characterBoxes ? recognizedCharacters(from: candidate) : []
                let text = characterBoxes
                    ? characters.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                    : candidate.string.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, !characterBoxes || !characters.isEmpty else { return nil }
                return .init(
                    text: text,
                    boundingRect: observation.boundingBox.cgRect,
                    direction: {
                        if #available(iOS 26.0, *) {
                            switch observation.textDirection {
                                case .topToBottom: return .topToBottom
                                case .leftToRight: return .leftToRight
                                case .rightToLeft: return .rightToLeft
                                case .none: return .unknown
                                @unknown default: return .unknown
                            }
                        } else {
                            return .unknown
                        }
                    }(),
                    confidence: candidate.confidence,
                    characters: characters
                )
            }
        } catch let error as VisionError {
            if case .requestCancelled = error {
                // no need to print error for cancel
            } else {
                LogManager.logger.error("OCR Failed: \(error)")
            }
            return []
        } catch {
            LogManager.logger.error("OCR Failed: \(error)")
            return []
        }
    }

    private func recognizedCharacters(from candidate: RecognizedText) -> [OCRCharacter] {
        let rawText = candidate.string
        guard !rawText.isEmpty else { return [] }

        var characters: [OCRCharacter] = []
        characters.reserveCapacity(rawText.count)
        for index in rawText.indices {
            let char = rawText[index]
            if char == "\n" || char == "\r" { continue }
            let range = index..<rawText.index(after: index)
            guard let box = candidate.boundingBox(for: range) else { continue }
            characters.append(.init(text: String(char), boundingRect: box.boundingBox.cgRect))
        }
        return characters
    }
}
