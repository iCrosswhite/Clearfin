//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

// Reads the text out of subtitle pictures using Apple's built-in text recognition.
// Usage: ocr <image> [<image> ...]   Prints one JSON object per line: {"file": ..., "text": ...}
import Foundation
import ImageIO
import Vision

func recognise(_ path: String) -> String {
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return "" }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = ["en-US"]
    request.usesLanguageCorrection = true
    let handler = VNImageRequestHandler(cgImage: image, options: [:])
    do { try handler.perform([request]) } catch { return "" }
    let observations = (request.results ?? []).sorted { $0.boundingBox.minY > $1.boundingBox.minY }
    return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
}

for path in CommandLine.arguments.dropFirst() {
    let text = recognise(path)
    let object: [String: String] = ["file": path, "text": text]
    if let data = try? JSONSerialization.data(withJSONObject: object),
       let line = String(data: data, encoding: .utf8)
    {
        print(line)
        fflush(stdout)
    }
}
