// Decoding pack audio into the clips a SoundSet holds: mono Float32 at the
// device rate, starting at the attack, at most one second long.
//
// Everything here runs on the background queue that loads a pack. Memory is
// the main concern after correctness:
//  * Files are read in fixed-size chunks and only the part a clip needs is
//    kept, so a 3-minute Mechvibes "single" file never sits in memory whole.
//  * The reusable chunk buffer is per reader and freed with it, so nothing
//    stays resident once a pack has been handed to the engine.
//
// Ogg Vorbis/Opus (the most common Mechvibes formats) go through ffmpeg when it
// is installed: the file is converted once to a cached WAV in
// ~/Library/Caches/Clacktile and that is decoded. Two reasons:
//  * AVFoundation on older releases in the supported range (macOS 13+) may
//    not open Ogg at all.
//  * Where AVFoundation does decode Vorbis (measured on macOS 27 with a test
//    file), its output starts 128 frames early relative to ffmpeg and to the PCM reference, which
//    would cut the first ~3 ms off every Mechvibes slice (slices are
//    millisecond offsets into one long file, so the timeline must be exact).
// Without ffmpeg, AVFoundation is still tried, so Ogg packs work on newer
// macOS out of the box; only when both fail does the user get the "install
// ffmpeg" message. Other formats are decoded natively, with ffmpeg as the
// fallback for anything AVFoundation rejects.

import AVFoundation
import Foundation

enum AudioDecode {
    /// Extensions treated as audio when scanning a pack folder.
    static let audioExtensions: Set<String> = [
        "wav", "wave", "aif", "aiff", "aifc", "caf", "mp3", "m4a", "aac", "mp4",
        "flac", "ogg", "oga", "opus",
    ]
    /// Containers decoded with ffmpeg first (see the header comment).
    static let ffmpegFirstExtensions: Set<String> = ["ogg", "oga", "opus"]

    // MARK: Clip shaping parameters

    /// Longest clip kept (seconds). Real switch sounds are 50-300 ms; this
    /// bounds memory and voice time for packs with long, sloppy slices.
    static let maxClipSeconds = 1.0
    /// Leading samples quieter than this (-50 dBFS) are silence to skip.
    static let onsetThreshold: Float = 0.003_162_3
    /// Trailing samples quieter than this (-60 dBFS) are trimmed.
    static let tailThreshold: Float = 0.001
    /// Kept before the onset so the very start of the transient survives,
    /// and faded in so a slice cut mid-waveform does not start with a step.
    static let prerollSeconds = 0.000_3
    /// Fade at the end so a clip cut by its slice or the 1 s cap never ends
    /// with a discontinuity (the mixer stops a voice at the last sample).
    static let fadeOutSeconds = 0.003
    /// Chunk size for streaming reads.
    static let chunkFrames: AVAudioFrameCount = 8192
    /// Real audio files use 8-384 kHz. A rate outside this range is a corrupt
    /// header (CAF stores it as a Float64, so 0.001 or 1e-300 open fine) and
    /// would make clip()/Resampler size buffers from it: gigabytes, or an
    /// Int overflow.
    static let sourceRateRange: ClosedRange<Double> = 1_000...1_000_000
    /// Decoded samples beyond +24 dBFS are garbage (a corrupt float file), not
    /// audio. They are zeroed like NaN/Inf so one bad file cannot overflow the
    /// resampler or set the pack-wide level that every other clip is scaled by.
    static let maxSampleMagnitude: Float = 16

    enum DecoderStrategy { case automatic, nativeOnly, ffmpegOnly }
    /// Test hook to exercise one decoding path regardless of the file type.
    /// Never set by the app; a test sets it while no load is running, hence
    /// `nonisolated(unsafe)` rather than a lock.
    nonisolated(unsafe) static var strategyForTesting: DecoderStrategy = .automatic

    // MARK: Reader

    /// An open audio file plus a reusable chunk buffer.
    ///
    /// Positioning: PCM files (WAV/AIFF/CAF and ffmpeg's cached WAVs) seek
    /// exactly, so `framePosition` is set directly. Compressed files are only
    /// ever decoded *forward*: AVAudioFile seeks in compressed streams restart
    /// the decoder without its pre-roll, and for Vorbis that was measured to
    /// emit a burst of junk at the seek point, which made every slice look
    /// non-silent from its first frame. Moving forward means decoding and
    /// discarding; moving backwards reopens the file. Callers decode slices
    /// in start order, so a whole pack costs one pass over the file.
    final class Reader {
        let url: URL                 // the pack's file (for messages)
        let decodedURL: URL          // what AVFoundation actually reads (may be a cached WAV)
        let sourceRate: Double
        let lengthFrames: Int64
        private var file: AVAudioFile
        private let chunk: AVAudioPCMBuffer
        private let isCompressed: Bool
        /// Next frame `file.read` will return (tracked for compressed files).
        private var position: Int64 = 0

        init(url: URL) throws {
            self.url = url
            let name = url.lastPathComponent
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw PackError.missingFile(name)
            }
            let ext = url.pathExtension.lowercased()
            let ffmpeg = FFmpeg.executable()
            let strategy = AudioDecode.strategyForTesting
            let ffmpegFirst = strategy == .ffmpegOnly
                || (strategy == .automatic && ffmpeg != nil && AudioDecode.ffmpegFirstExtensions.contains(ext))

            var firstError: Error?
            var opened: (AVAudioFile, AVAudioPCMBuffer, URL)?
            func tryFFmpeg() {
                guard let ffmpeg else { return }
                do {
                    let wav = try FFmpeg.cachedWAV(for: url, ffmpeg: ffmpeg)
                    let (f, b) = try Reader.openAndProbe(wav)
                    opened = (f, b, wav)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            func tryNative() {
                do {
                    let (f, b) = try Reader.openAndProbe(url)
                    opened = (f, b, url)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            if ffmpegFirst {
                tryFFmpeg()
                if opened == nil && strategy == .automatic { tryNative() }
            } else {
                tryNative()
                if opened == nil && strategy == .automatic { tryFFmpeg() }
            }

            guard let (f, b, decoded) = opened else {
                if ffmpeg == nil && (AudioDecode.ffmpegFirstExtensions.contains(ext) || strategy == .ffmpegOnly) {
                    throw PackError.needsFFmpeg(name)
                }
                if let packError = firstError as? PackError { throw packError }
                throw PackError.decodeFailed(name, firstError.map { ($0 as NSError).localizedDescription }
                                                    ?? "unsupported audio format")
            }
            chunk = b
            decodedURL = decoded
            sourceRate = f.processingFormat.sampleRate
            lengthFrames = f.length
            isCompressed = f.fileFormat.streamDescription.pointee.mFormatID != kAudioFormatLinearPCM
            if isCompressed {
                // Start from a freshly opened decoder rather than seeking back
                // to 0 after the probe read (see the type comment).
                file = try Reader.openFloat(decoded)
            } else {
                f.framePosition = 0
                file = f
            }
            position = 0
        }

        private static func openFloat(_ url: URL) throws -> AVAudioFile {
            try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        }

        /// Positions the reader so the next read returns frame `frame`.
        private func move(to frame: Int64) throws {
            guard isCompressed else {
                file.framePosition = frame
                position = frame
                return
            }
            if frame < position {
                file = try Reader.openFloat(decodedURL)
                position = 0
            }
            while position < frame {
                let want = AVAudioFrameCount(min(Int64(AudioDecode.chunkFrames), frame - position))
                chunk.frameLength = 0
                try file.read(into: chunk, frameCount: want)
                if chunk.frameLength == 0 { break } // shorter than reported: reads below return nothing
                position += Int64(chunk.frameLength)
            }
        }

        /// Opens deinterleaved Float32 and reads one chunk, because some
        /// formats open fine and only fail on the first read.
        private static func openAndProbe(_ url: URL) throws -> (AVAudioFile, AVAudioPCMBuffer) {
            let f = try openFloat(url)
            let format = f.processingFormat
            guard AudioDecode.sourceRateRange.contains(format.sampleRate), format.channelCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AudioDecode.chunkFrames) else {
                throw PackError.decodeFailed(url.lastPathComponent, "unsupported audio format")
            }
            if f.length > 0 {
                try f.read(into: buffer, frameCount: min(AudioDecode.chunkFrames, AVAudioFrameCount(min(f.length, Int64(UInt32.max)))))
            }
            return (f, buffer)
        }

        /// Streams frames [start, start + window) as mono (channel average),
        /// skipping leading silence, and returns at most `keep` frames counted
        /// from `preroll` frames before the onset. Empty if the window is silent.
        func extractMono(start: Int64, window: Int64, keep: Int, preroll: Int) throws -> [Float] {
            let begin = max(0, min(start, lengthFrames))
            let end = begin + min(max(0, window), lengthFrames - begin) // cannot overflow
            guard end > begin, keep > 0 else { return [] }
            try move(to: begin)

            let channels = Int(file.processingFormat.channelCount)
            let scale = 1 / Float(channels)
            var out: [Float] = []
            var history = [Float](repeating: 0, count: max(preroll, 0)) // ring of pre-onset samples
            var historyCount = 0
            var historyHead = 0
            var started = false
            var cursor = begin

            while cursor < end && out.count < keep {
                let want = AVAudioFrameCount(min(Int64(AudioDecode.chunkFrames), end - cursor))
                chunk.frameLength = 0
                try file.read(into: chunk, frameCount: want)
                let got = Int(chunk.frameLength)
                if got == 0 { break }       // truncated/odd files: stop at what decodes
                position += Int64(got)
                cursor += Int64(got)
                guard let data = chunk.floatChannelData else { break }

                var i = 0
                while i < got && out.count < keep {
                    var s: Float = 0
                    for c in 0..<channels { s += data[c][i] }
                    s *= scale
                    if !(abs(s) <= AudioDecode.maxSampleMagnitude) { s = 0 } // also NaN/Inf
                    if started {
                        out.append(s)
                    } else if abs(s) >= AudioDecode.onsetThreshold {
                        started = true
                        out.reserveCapacity(min(keep, Int(end - cursor) + got + preroll))
                        // Replay the pre-onset history in order.
                        let n = historyCount
                        for k in 0..<n {
                            out.append(history[(historyHead - n + k + history.count) % history.count])
                        }
                        out.append(s)
                    } else if !history.isEmpty {
                        history[historyHead] = s
                        historyHead = (historyHead + 1) % history.count
                        historyCount = min(historyCount + 1, history.count)
                    }
                    i += 1
                }
            }
            if out.count > keep { out.removeLast(out.count - keep) }
            return out
        }
    }

    // MARK: Clips

    /// Decodes one clip: `startMs`/`durationMs` select a slice (nil = from the
    /// start / to the end of the file). Returns mono samples at `targetRate`,
    /// shaped (onset-trimmed, capped at 1 s, tail-trimmed, faded), or nil when
    /// the slice is out of range or silent. Gain and peak limiting are applied
    /// pack-wide later, so relative levels between clips are preserved.
    static func clip(from reader: Reader, startMs: Double?, durationMs: Double?,
                     targetRate: Double) throws -> [Float]? {
        let rate = reader.sourceRate
        // startMs/durationMs come from untrusted pack JSON (any finite number,
        // e.g. 1e300): range-check in Double and convert only values known to
        // fit, so Int64(...) can never overflow.
        let length = Double(reader.lengthFrames)            // exact: lengths < 2^53
        let startPos = ((startMs ?? 0) / 1000 * rate).rounded()
        guard startPos >= 0, startPos < length else { return nil }
        let startFrame = Int64(startPos)
        let window: Int64
        if let d = durationMs {
            guard d > 0 else { return nil }
            // min() also absorbs +inf from d / 1000 * rate overflowing.
            window = Int64(min((d / 1000 * rate).rounded(.up), length - startPos))
        } else {
            window = reader.lengthFrames - startFrame
        }
        let preroll = max(1, Int((prerollSeconds * rate).rounded()))
        // A few extra source frames so the resampler's kernel has real
        // signal right up to the 1 s cut instead of zero padding.
        let keep = Int((maxClipSeconds * rate).rounded(.up)) + preroll + 64
        var mono = try reader.extractMono(start: startFrame, window: window, keep: keep, preroll: preroll)
        guard !mono.isEmpty else { return nil }

        let maxFrames = Int((maxClipSeconds * targetRate).rounded())
        mono = Resampler.resample(mono, from: rate, to: targetRate, maxOutput: maxFrames)
        if mono.count > maxFrames { mono.removeLast(mono.count - maxFrames) }
        shape(&mono, sampleRate: targetRate)
        return mono.isEmpty ? nil : mono
    }

    /// Tail trim + fades, in place. Separate from decoding so it can be tested.
    static func shape(_ samples: inout [Float], sampleRate: Double) {
        // Trim the quiet tail, keeping 2 ms after the last audible sample so
        // the natural decay is not chopped.
        if let last = samples.lastIndex(where: { abs($0) >= tailThreshold }) {
            let keepTo = min(samples.count, last + 1 + Int(0.002 * sampleRate))
            if keepTo < samples.count { samples.removeLast(samples.count - keepTo) }
        } else {
            samples.removeAll()
            return
        }
        let n = samples.count
        let fadeIn = min(n / 4, max(1, Int((prerollSeconds * sampleRate).rounded())))
        for i in 0..<fadeIn {
            // Raised cosine: 0 -> 1 without a slope discontinuity.
            let g = 0.5 - 0.5 * cos(Float.pi * Float(i) / Float(fadeIn))
            samples[i] *= g
        }
        let fadeOut = min(n / 4, Int((fadeOutSeconds * sampleRate).rounded()))
        if fadeOut > 0 {
            for i in 0..<fadeOut {
                let g = 0.5 - 0.5 * cos(Float.pi * Float(i + 1) / Float(fadeOut + 1))
                samples[n - 1 - i] *= g
            }
        }
    }
}

// MARK: - ffmpeg conversion + cache

enum FFmpeg {
    static let candidates = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
    /// Upper bound for one conversion; packs are seconds to minutes of audio.
    static let timeoutSeconds = 120.0

    static func executable() -> URL? {
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches")
        return base.appendingPathComponent("Clacktile", isDirectory: true)
    }

    /// Cache file name: `<hash(path)>-<hash(path, mtime, size)>.wav`. The
    /// first half lets a re-conversion delete stale versions of the same
    /// source file so the cache does not grow every time a pack is edited.
    static func cacheURL(for source: URL) throws -> URL {
        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try FileManager.default.attributesOfItem(atPath: source.path)
        } catch {
            throw PackError.missingFile(source.lastPathComponent)
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let path = source.standardizedFileURL.path
        let pathHash = fnv1a64(path)
        let versionHash = fnv1a64("\(path)\u{0}\(Int64((mtime * 1000).rounded()))\u{0}\(size)")
        return cacheDirectory.appendingPathComponent(
            String(format: "%016llx-%016llx.wav", pathHash, versionHash))
    }

    /// Returns a WAV (original channels and rate, float32) for `source`,
    /// converting it with ffmpeg on a cache miss.
    static func cachedWAV(for source: URL, ffmpeg: URL) throws -> URL {
        let target = try cacheURL(for: source)
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? NSNumber,
           size.int64Value > 44 {
            // Cache hit. Touch it so the age-based prune below means "unused for".
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
            return target
        }
        try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        // Write to a unique temp name and rename into place, so a crash or a
        // concurrent load never leaves a half-written file under the cache name.
        let temp = cacheDirectory.appendingPathComponent(".tmp-\(UUID().uuidString).wav")
        defer { try? fm.removeItem(at: temp) }

        let process = Process()
        process.executableURL = ffmpeg
        // Arguments array, no shell: file names with spaces/quotes are safe.
        // Channels and rate are kept as-is; downmixing (true average) and
        // resampling happen in our own code for consistency with other formats.
        process.arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-i", source.path,
            "-vn", "-map", "0:a:0",
            "-c:a", "pcm_f32le", "-f", "wav",
            temp.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw PackError.conversionFailed(source.lastPathComponent,
                                             "could not start ffmpeg: \(error.localizedDescription)")
        }
        // Kill a hung ffmpeg; the read below then sees EOF and we report it.
        let watchdog = DispatchWorkItem { [weak process] in
            if let p = process, p.isRunning { p.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: watchdog)
        // Reading to EOF before waiting avoids the classic pipe deadlock
        // (ffmpeg blocking on a full stderr pipe while we wait for it to exit).
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()

        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            var detail = String(decoding: errData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.count > 300 { detail = String(detail.prefix(300)) + "…" }
            if process.terminationReason == .uncaughtSignal { detail = "ffmpeg timed out or was killed. " + detail }
            throw PackError.conversionFailed(source.lastPathComponent,
                                             detail.isEmpty ? "ffmpeg exited with status \(process.terminationStatus)" : detail)
        }

        pruneCache(keeping: target, temp: temp)
        if fm.fileExists(atPath: target.path) {
            // Another load converted the same file concurrently; theirs is as good.
            return target
        }
        do {
            try fm.moveItem(at: temp, to: target)
        } catch {
            if fm.fileExists(atPath: target.path) { return target }
            throw PackError.conversionFailed(source.lastPathComponent,
                                             "could not write cache file: \(error.localizedDescription)")
        }
        return target
    }

    /// Unused cache entries for this source are deleted after each conversion.
    static let unusedEntryLifetime: TimeInterval = 30 * 86_400

    /// Runs after a conversion (a cache miss: a new, edited or renamed pack),
    /// on the background load queue, so it adds nothing to the main thread or
    /// the key-to-sound path and needs no list of packs. Deletes:
    ///  * older conversions of the same source (same path-hash prefix);
    ///  * `.tmp-*` files left by a crash or kill mid-conversion (older than
    ///    two timeouts, so a conversion still running elsewhere is safe);
    ///  * any `.wav` unused for 30 days (deleted or renamed packs). Hits
    ///    refresh the date, so a wrongly deleted entry only costs a reconversion.
    static func pruneCache(keeping target: URL, temp: URL) {
        let prefix = String(target.lastPathComponent.prefix(17)) // "<16 hex>-"
        _ = pruneCache(in: target.deletingLastPathComponent(),
                       keeping: [target.lastPathComponent, temp.lastPathComponent],
                       samePathPrefix: prefix, now: Date())
    }

    /// Returns the number of files removed.
    static func pruneCache(in directory: URL, keeping keep: Set<String>, samePathPrefix: String?,
                           now: Date) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in entries where !keep.contains(name) {
            let url = directory.appendingPathComponent(name)
            let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            let age = now.timeIntervalSince(modified ?? now)
            let stale = (samePathPrefix.map { name.hasPrefix($0) } ?? false)
                || (name.hasPrefix(".tmp-") && age > 2 * timeoutSeconds)
                || (name.hasSuffix(".wav") && age > unusedEntryLifetime)
            if stale, (try? fm.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    /// FNV-1a, 64-bit: tiny, stable across launches (unlike Hasher), and
    /// collisions only cost a redundant conversion.
    static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return hash
    }
}
