import Foundation

// Compile with the actual shipping model sources; no copied decoder rules.
@main struct Compatibility {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        var assertions = 0
        func check(_ condition: Bool, _ message: String) throws {
            guard condition else { throw NSError(domain: message, code: 1) }
            assertions += 1
        }
        func rejected(_ action: () throws -> Void) throws {
            do { try action() } catch { assertions += 1; return }
            throw NSError(domain: "Invalid manifest accepted", code: 1)
        }
        if CommandLine.arguments.count > 2 {
            let url = URL(fileURLWithPath: CommandLine.arguments[2])
            let manifest = try DepthTrackManifest.load(from: url)
            try manifest.validate()
            print("PASS returned depth manifest: \(manifest.frameCount) frames, \(manifest.width)x\(manifest.height), \(manifest.duration)s, model=\(manifest.depthModel)")
        }
        for id in ["1", "2"] {
            var m = try DepthTrackManifest.load(from: root.appendingPathComponent("swift/App/DepthTracks/\(id)/manifest.json"))
            try m.validate()
            assertions += 1
            m.version = 2
            try rejected { try m.validate() }
            m.version = 1
            m.metricCalibration = true
            try rejected { try m.validate() }
            m.metricCalibration = false
            m.foregroundAlpha = "alpha.mp4"; m.background = nil; m.backgroundDepth = nil
            try rejected { try m.validate() }
            m.foregroundAlpha = nil
            m.sourceDuration = m.duration + 1
            try rejected { try m.validate() }
        }
        let source = root.appendingPathComponent("swift/App/SplatVideosSample/4")
        let sequence = try SplatSequence.load(from: source)
        try check(sequence.frameIndex(at: 0) == 0, "zero timestamp")
        try check(sequence.frameIndex(at: sequence.duration) == 0, "loop boundary")
        let end = sequence.frameBlend(at: sequence.frames.last!.time)
        try check(end.current == end.next && end.fraction == 0, "last frame held")
        let half = sequence.frameBlend(at: sequence.frames[1].time / 2)
        try check(half.current == 0 && half.next == 1 && abs(half.fraction - 0.5) < 0.001, "screen dissolve")
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let original = try JSONSerialization.jsonObject(with: Data(contentsOf: source.appendingPathComponent("sequence.json"))) as! [String: Any]
        for mutation in 0..<4 {
            var json = original
            var frames = json["frames"] as! [[String: Any]]
            if mutation == 0 { json["coordinateSystem"] = "opengl" }
            if mutation == 1 { frames[0]["time"] = 0.01 }
            if mutation == 2 { frames[1]["time"] = frames[0]["time"] }
            if mutation == 3 { frames[0]["file"] = "sub/frame.splat" }
            json["frames"] = frames
            try JSONSerialization.data(withJSONObject: json).write(to: temporary.appendingPathComponent("sequence.json"))
            try rejected { _ = try SplatSequence.load(from: temporary) }
        }
        print("PASS: \(assertions) actual Swift decoder/timeline compatibility assertions")
    }
}
