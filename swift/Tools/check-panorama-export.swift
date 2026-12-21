import AVFoundation

/// Run on macOS with the bundled source path and a scratch output directory.
/// Compare a decoded frame inside each edit with its source using ffmpeg.
@main
struct CheckPanoramaExport {
    static func main() async throws {
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let folder = URL(fileURLWithPath: CommandLine.arguments[2])
        let inputs = [("normal", 16.2, "0", "16.2"), ("loop", 58.0, "2.533333", "15.5")]
        for (name, start, sample, original) in inputs {
            let result = folder.appendingPathComponent("\(name)-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: result) }
            try await NowayPanoramaExport.write(
                source: source, start: CMTime(seconds: start, preferredTimescale: 600),
                duration: CMTime(seconds: 5, preferredTimescale: 600), to: result
            )
            let asset = AVURLAsset(url: result)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            let duration = try await asset.load(.duration)
            precondition(tracks.count == 1 && audio.isEmpty && abs(duration.seconds - 5) < 0.02)
            let size = try await tracks[0].load(.naturalSize)
            precondition(size == CGSize(width: 7680, height: 3840))
            let expected = try frameHash(source, at: original)
            let actual = try frameHash(result, at: sample)
            precondition(actual == expected, "Decoded pixels differ in \(name)")
            print("\(name) passed")
        }
    }

    static func frameHash(_ file: URL, at time: String) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["ffmpeg", "-v", "error", "-hwaccel", "videotoolbox", "-ss", time,
                             "-i", file.path, "-map", "0:v", "-frames:v", "1", "-pix_fmt", "yuv420p", "-f", "md5", "-"]
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        precondition(process.terminationStatus == 0 && !data.isEmpty)
        return data
    }
}
