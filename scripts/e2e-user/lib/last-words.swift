// The end of a dictation is in view (#20, scenarios DA1 and DA3): the lowest line of bench words in a picture ends with WORD.
//   swift last-words.swift PICTURE WORD
// The sound of the scenario stops in the middle of the ten words, so no other line of the field ends with its last word.
import Foundation
import Vision

let bench: Set = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet"]
guard CommandLine.arguments.count == 3 else { fatalError("last-words.swift PICTURE WORD") }
let request = VNRecognizeTextRequest()
request.recognitionLevel = .accurate
request.usesLanguageCorrection = false
try VNImageRequestHandler(url: URL(fileURLWithPath: CommandLine.arguments[1])).perform([request])
let lines = (request.results ?? []).compactMap { line -> (y: CGFloat, words: [String])? in
    let words = (line.topCandidates(1).first?.string ?? "").lowercased().split(separator: " ").map(String.init)
    return words.contains(where: bench.contains) ? (line.boundingBox.minY, words) : nil
}
guard let last = lines.min(by: { $0.y < $1.y })?.words else { print("no dictated words in the picture"); exit(1) }
print("the last line in view: \(last.joined(separator: " "))")
exit(last.last == CommandLine.arguments[2] ? 0 : 1)
