// © 2026 High Gain Design. All rights reserved.

import Foundation

enum HostedSpeechResponse {
    private struct Result: Decodable {
        let text: String?
        let segments: [Item]?
        let words: [Item]?
        let results: DeepgramResult?
    }

    private struct DeepgramResult: Decodable {
        struct Channel: Decodable {
            struct Alternative: Decodable {
                let transcript: String?
                let words: [Item]?
            }
            let alternatives: [Alternative]
        }
        let utterances: [Item]?
        let channels: [Channel]?
    }

    private struct Item: Decodable {
        let text: String
        let start: Double?
        let end: Double?
        let speaker: String?

        private enum CodingKeys: String, CodingKey {
            case text, transcript, punctuated_word, word, start, end, speaker
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let content = [.text, .transcript, .punctuated_word, .word] as [CodingKeys]
            text = content.compactMap { try? fields.decode(String.self, forKey: $0) }.first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            start = try? fields.decode(Double.self, forKey: .start)
            end = try? fields.decode(Double.self, forKey: .end)
            if let index = try? fields.decode(Int.self, forKey: .speaker) {
                speaker = String(index)
            } else {
                let label = try? fields.decode(String.self, forKey: .speaker).trimmingCharacters(in: .whitespacesAndNewlines)
                speaker = label?.isEmpty == false ? label : nil
            }
        }
    }

    static func segments(from data: Data, provider: HostedSpeechProvider, diarize: Bool) throws -> [Transcript.Segment] {
        let response: Result
        do { response = try JSONDecoder().decode(Result.self, from: data) }
        catch { throw HostedSpeechError.invalidResponse }
        let utterances: [Item]
        let words: [Item]
        let transcript: String?
        if provider == .deepgram {
            guard let results = response.results else { throw HostedSpeechError.invalidResponse }
            let alternative = results.channels?.first?.alternatives.first
            utterances = results.utterances ?? []
            words = alternative?.words ?? []
            transcript = alternative?.transcript
        } else {
            utterances = response.segments ?? []
            words = response.words ?? []
            transcript = response.text
        }

        // Some providers put the only native speaker assignments on the individual words.
        let useWords = diarize && !words.isEmpty && words.allSatisfy { $0.speaker != nil }
            && !utterances.allSatisfy { $0.speaker != nil }
        if !useWords, let timed = timedSegments(utterances, diarize: diarize, groupWords: false) { return timed }
        if let timed = timedSegments(words, diarize: diarize, groupWords: diarize && words.allSatisfy { $0.speaker != nil }) { return timed }
        if useWords, let timed = timedSegments(utterances, diarize: diarize, groupWords: false) { return timed }

        // Keeping the full text avoids silently dropping words with missing or invalid timing.
        var text = transcript?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if text.isEmpty {
            let items = utterances.isEmpty ? words : utterances
            text = items.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
        }
        guard !text.isEmpty else { throw HostedSpeechError.emptyTranscript }
        return [Transcript.Segment(startTime: 0, endTime: 0, text: text)]
    }

    private static func timedSegments(_ items: [Item], diarize: Bool, groupWords: Bool) -> [Transcript.Segment]? {
        guard !items.isEmpty else { return nil }
        var speakers: [String: String] = [:]
        var segments: [Transcript.Segment] = []
        var lastStart = 0.0
        for item in items {
            guard !item.text.isEmpty, let start = item.start, let end = item.end,
                  start.isFinite, end.isFinite, start >= lastStart, end > start, end <= Double(Int32.max)
            else { return nil }
            lastStart = start
            var speakerID: String?
            if diarize, let label = item.speaker {
                if speakers[label] == nil { speakers[label] = "Speaker \(speakers.count + 1)" }
                speakerID = speakers[label]
            }
            if groupWords, let previous = segments.last, previous.speakerID == speakerID,
               end - previous.startTime <= 5, start - previous.endTime < 1.5, previous.text.utf8.count < 512 {
                segments[segments.count - 1] = Transcript.Segment(startTime: previous.startTime, endTime: max(end, previous.endTime),
                                                                text: previous.text + " " + item.text, speakerID: speakerID)
            } else {
                segments.append(Transcript.Segment(startTime: start, endTime: end, text: item.text, speakerID: speakerID))
            }
        }
        return segments
    }
}
