import AVFoundation
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox

public enum VideoCopyError: Error, Sendable, Equatable {
    /// No picture track, or one that macOS cannot decode; the original has to stay. The text is for the log.
    case cannotMake(String)
    /// The finished file did not play back.
    case damaged(path: String)
    /// AVFoundation gave no more samples, took no more, or did not finish the file.
    case stalled
}

/// The small video: it plays when the original left the Mac, and it is what a shared link sends. An MP4 of 1080p at
/// most, with the frames, the turn and the sound of the original, ready to play from its first byte. It has no metadata:
/// no place and no camera.
///
/// The file ends with a `FileSeal`: a checksum over everything, and whose video it is. A file for a shared link says
/// nothing about its original.
public enum VideoCopy {
    /// The format of the seal's payload. The app reads this one and every older one.
    public static let version = 1

    struct Info: Codable, Equatable {
        var version: Int
        /// The original this video belongs to; nil in a file for a shared link.
        var contentHash: String?
    }

    static let seal = FileSeal(identifier: Array("Album small vid\0".utf8))

    public enum Codec: Sendable {
        /// For this Mac: 10 bits, and HDR stays HDR.
        case hevc
        /// For every browser: 8 bits, HDR is converted to normal range.
        case h264
    }

    /// The most pixels on the short edge; a smaller video keeps its size.
    public static let shortEdge = 1080.0

    /// What the tests change.
    struct Options {
        var shortEdge = VideoCopy.shortEdge
        /// False: encodes on the processor only.
        var usesHardwareEncoder = true
        /// Called when every sample is written and the writer has begun to finish the file.
        var onFinish: @Sendable () -> Void = {}
    }

    /// The turn to encode: one video at a time in a process.
    static let turn = OneAtATime()

    /// Returns when no video is being encoded, and none begins after it. Only for the end of the process: the turn is never
    /// given back.
    public static func endForGood() async { await endForGood(turn) }

    static func endForGood(_ turn: OneAtATime) async { try? await turn.take() }

    /// Makes the small video of `original` at `url`. `progress` goes from 0 to 1, from any thread. `contentHash` is the one
    /// the catalog has (SHA-256, lowercase hex); when the file has another one, this throws `OriginalDamagedError`. Nil
    /// for a video that leaves this Mac: then nothing checks the original.
    ///
    /// The file gets its name only when it is complete and plays. A cancelled task and every error leave nothing behind,
    /// and an older file at `url` as it was.
    ///
    /// One video is made at a time in a process; a later call waits for its turn. However the call ends, its encoder has
    /// stopped when it returns. So before the process ends, the caller has to cancel the task **and await it**. macOS 26.1
    /// had a kernel panic in the driver of the hardware encoder seconds after a process was killed in the middle of an
    /// encode and the next one started.
    ///
    /// `willEncode` is called when this video has its turn and its original was checked, right before the encoder starts.
    /// An error of it ends the call, and nothing is encoded.
    public static func write(
        from original: URL, contentHash: String?, to url: URL, codec: Codec, willEncode: @Sendable () throws -> Void = {},
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await write(
            from: original, contentHash: contentHash, to: url, codec: codec, options: Options(), willEncode: willEncode,
            progress: progress)
    }

    static func write(
        from original: URL, contentHash: String?, to url: URL, codec: Codec, options: Options,
        willEncode: @Sendable () throws -> Void = {}, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await turn.take()
        defer { turn.give() }
        // A video is too large for the memory, so it is read twice: here, and by the encoder. Open is what happens in
        // between: a file that somebody changes just then, or a disk that gives other bytes the second time and
        // reports no error. A read error throws, and so does a part that cannot be decoded.
        if let contentHash { try Original.check(original, contentHash: contentHash) }
        let source = try await Source(url: original)
        let partial = try PartialFile(for: url, inOwnFolder: true)
        do {
            try Task.checkCancellation()
            try willEncode()
            try await transcode(source, to: partial.url, codec: codec, options: options, progress: progress)
            try Task.checkCancellation()
            try seal.close(partial.url, payload: JSONEncoder().encode(Info(version: version, contentHash: contentHash)))
            try partial.flush()
            guard await check(partial.url, contentHash: contentHash)
            else { throw VideoCopyError.damaged(path: original.path) }
            try Task.checkCancellation()
            try partial.publish()
        } catch {
            partial.remove()
            // AVFoundation reports a cancel in its own words.
            throw Task.isCancelled ? CancellationError() : error
        }
        progress(1)
    }

    /// True when the file is a small video of the original with this content hash, whole and unchanged (it reads every
    /// byte), and plays: frames at the start, in the middle and at the end can be decoded.
    ///
    /// Nil asks for a file for a shared link: one that belongs to no original. A file that names one is not good then.
    ///
    /// False is no proof of damage. It can also mean that the task was cancelled, or that the file cannot be read right
    /// now (its disk is away or busy). Nobody may delete a file because of it.
    public static func check(_ url: URL, contentHash: String?) async -> Bool {
        guard let payload = try? seal.payload(of: url), let info = try? JSONDecoder().decode(Info.self, from: payload),
              info.version <= version, info.contentHash == contentHash, boxesFillFile(url)
        else { return false }
        // The name can end in `.partial`.
        let asset = AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: "video/mp4"])
        // Of the picture: the sound can be longer.
        guard (try? await asset.load(.isPlayable)) == true,
              let track = try? await asset.loadTracks(withMediaType: .video).first,
              let range = try? await track.load(.timeRange), range.isValid, range.duration > .zero
        else { return false }
        let second = CMTime(value: 1, timescale: 1)
        let middle = range.start + CMTimeMultiplyByFloat64(range.duration, multiplier: 0.5)
        for start in [range.start, middle, CMTimeMaximum(range.start, range.end - second)] {
            guard (try? await decodes(asset, track, CMTimeRange(start: start, duration: second))) == true else { return false }
        }
        return true
    }

    // MARK: The original

    private struct Source {
        let asset: AVURLAsset
        let video: AVAssetTrack
        let sound: [AVAssetTrack]
        /// The end of the picture; the sound can be longer or shorter.
        let end: CMTime
        /// As stored, before the turn.
        let size: CGSize
        let transform: CGAffineTransform
        let frameRate: Double
        /// Bits per second of the picture; 0 when the file does not say.
        let dataRate: Double

        init(url: URL) async throws {
            asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            // A phone adds tracks that no player shows (depth, for one); they are switched off.
            guard let video = try await Self.enabled(asset.loadTracks(withMediaType: .video)).first
            else { throw VideoCopyError.cannotMake("The file has no video.") }
            guard try await video.load(.isDecodable)
            else { throw VideoCopyError.cannotMake("macOS cannot decode the video.") }
            self.video = video
            let (size, transform, frameRate, dataRate, range) = try await video.load(
                .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate, .timeRange)
            guard size.width >= 2, size.height >= 2, range.isValid, range.end.isNumeric, range.duration > .zero
            else { throw VideoCopyError.cannotMake("The video has no size or no length.") }
            (self.size, self.transform, end) = (size, transform, range.end)
            self.frameRate = frameRate > 0 ? Double(frameRate) : 30
            self.dataRate = Double(dataRate)

            let tracks = try await Self.enabled(asset.loadTracks(withMediaType: .audio))
            var sound: [AVAssetTrack] = []
            for track in tracks where try await track.load(.isDecodable) { sound.append(track) }
            // Without its sound the copy would not stand in for the original.
            guard sound.isEmpty == tracks.isEmpty
            else { throw VideoCopyError.cannotMake("macOS cannot decode the sound.") }
            self.sound = sound
        }

        private static func enabled(_ tracks: [AVAssetTrack]) async throws -> [AVAssetTrack] {
            var result: [AVAssetTrack] = []
            for track in tracks where try await track.load(.isEnabled) { result.append(track) }
            return result
        }

        /// The turn of the original for a picture of `size`, which starts at the origin again after it.
        func turn(for size: CGSize) -> CGAffineTransform {
            var turn = transform
            (turn.tx, turn.ty) = (0, 0)
            let turned = CGRect(origin: .zero, size: size).applying(turn)
            (turn.tx, turn.ty) = (-turned.minX, -turned.minY)
            return turn
        }
    }

    // MARK: Writing

    /// Even numbers of pixels, as the encoders need them.
    static func smallSize(of size: CGSize, shortEdge: Double = shortEdge) -> CGSize {
        let scale = min(1, shortEdge / min(size.width, size.height))
        func even(_ length: CGFloat) -> CGFloat { max(2, (length * scale / 2).rounded() * 2) }
        return CGSize(width: even(size.width), height: even(size.height))
    }

    private static func transcode(
        _ source: Source, to url: URL, codec: Codec, options: Options, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let reader = try AVAssetReader(asset: source.asset)
        let writer = try AVAssetWriter(url: url, fileType: .mp4)
        // The index comes first, so a player starts before it has the whole file.
        writer.shouldOptimizeForNetworkUse = true

        let size = smallSize(of: source.size, shortEdge: options.shortEdge)
        let picture = AVAssetReaderTrackOutput(track: source.video, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: codec == .hevc
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        let video = AVAssetWriterInput(
            mediaType: .video, outputSettings: videoSettings(source, size: size, codec: codec, options: options))
        video.transform = source.turn(for: size)
        var pairs: [(output: AVAssetReaderTrackOutput, input: AVAssetWriterInput)] = [(picture, video)]
        for track in source.sound {
            let (samples, sound) = try await soundSettings(track)
            pairs.append((
                AVAssetReaderTrackOutput(track: track, outputSettings: samples),
                AVAssetWriterInput(mediaType: .audio, outputSettings: sound)))
        }
        let lines = try pairs.map { output, input in
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output), writer.canAdd(input)
            else { throw VideoCopyError.cannotMake("The tracks cannot be converted.") }
            // These two add the track as well.
            return Line(from: reader.outputProvider(for: output), to: writer.inputReceiver(for: input))
        }
        let length = source.end.seconds, activity = Activity()
        // The watch over a reader that hangs runs beside the tracks.
        nonisolated(unsafe) let hanging = reader
        try await Encode(
            start: {
                try reader.start()
                try writer.start()
                writer.startSession(atSourceTime: .zero)
            },
            tracks: lines.enumerated().map { index, line in
                {
                    var furthest = 0.0
                    try await line.run(activity) { time in
                        // Not 1 before the file has its name.
                        let share = min(0.99, time.seconds / length)
                        guard index == 0, share >= furthest + 0.01 else { return }
                        furthest = share
                        progress(share)
                    }
                }
            },
            stopReading: { if hanging.status == .reading { hanging.cancelReading() } },
            finish: {
                writer.finishWriting(completionHandler: $0)
                options.onFinish()
            },
            stopWriting: { if writer.status == .writing { writer.cancelWriting() } }
        ).run(activity)
        // A part of the original that cannot be read ends the samples early.
        guard reader.status == .completed else { throw reader.error ?? VideoCopyError.cannotMake("The video ends early.") }
        guard writer.status == .completed else { throw writer.error ?? VideoCopyError.damaged(path: url.path) }
    }

    /// One encode from its start to its end. In parts, so that the tests can put others there: ones that never answer.
    struct Encode {
        var start: () throws -> Void
        var tracks: [@Sendable () async throws -> Void]
        /// Also has to free a track that waits for the reader.
        var stopReading: @Sendable () -> Void
        /// Calls back when the file is finished, or when `stopWriting` ended that.
        var finish: (@escaping @Sendable () -> Void) -> Void
        /// Comes back when the encoder has stopped.
        var stopWriting: () -> Void

        /// However this ends, the encoder has stopped when it returns. That comes before the limit: a `stopWriting` that
        /// takes long is waited for.
        func run(_ activity: Activity) async throws {
            do {
                try start()
                activity.touch()
                // The writer takes the tracks side by side, so they have to come side by side too.
                try await VideoCopy.sideBySide(tracks, activity, free: stopReading)
                try Task.checkCancellation()
                let isFinished = Mutex(false)
                activity.touch()
                finish { isFinished.withLock { $0 = true } }
                try await activity.wait { isFinished.withLock { $0 } }
            } catch {
                stopReading()
                stopWriting()
                throw error
            }
        }
    }

    /// One track on its way from the reader to the writer. Only the one task that runs it touches the two ends.
    private struct Line: @unchecked Sendable {
        let from: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
        let to: AVAssetWriterInput.SampleBufferReceiver

        func run(_ activity: Activity, written: (CMTime) -> Void) async throws {
            // Also after an error: the writer lets the other tracks wait until this one has more, or has ended.
            defer { to.finish() }
            while let sample = try await from.next() {
                try Task.checkCancellation()
                activity.touch()
                let time = sample.presentationTimeStamp
                // Asks again and again on purpose. The receiver's own waiting `append` misses its wake-up at times
                // (macOS 26.1: about one video in 40 never ended).
                try await activity.wait { try to.appendImmediately(sample) }
                if time.isNumeric { written(time) }
            }
        }
    }

    /// Runs the parts at the same time. The first error stops the others (`waitForAll` would let them run to their end).
    ///
    /// When nothing moved for the whole limit, `free` has to end the wait of a part that does not hear a cancel, and this
    /// throws `stalled`.
    static func sideBySide(
        _ parts: [@Sendable () async throws -> Void], _ activity: Activity, free: @escaping @Sendable () -> Void
    ) async throws {
        // Not one of the group: a cancel would end the watch too, while a part still hangs.
        let watch = Task {
            while !activity.isStalled { try await Task.sleep(for: min(activity.limit / 4, .seconds(1))) }
            free()
        }
        var failure: (any Error)?
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for part in parts { group.addTask { try await part() } }
                for try await _ in group {}
            }
        } catch {
            failure = error
        }
        watch.cancel()
        if case .success = await watch.result { throw VideoCopyError.stalled }
        if let failure { throw failure }
    }

    /// Knows when a sample last moved, of any track: one track can wait long while another one moves.
    final class Activity: Sendable {
        let limit: Duration
        // Not the time that the Mac sleeps.
        private let last = Mutex(SuspendingClock.now)

        init(limit: Duration = .seconds(60)) { self.limit = limit }

        func touch() { last.withLock { $0 = .now } }

        /// Nothing moved for the whole limit.
        var isStalled: Bool { last.withLock { SuspendingClock.now - $0 } >= limit }

        /// Asks until it is done. Throws when nothing moved for the whole limit.
        func wait(until isDone: () throws -> Bool) async throws {
            while try !isDone() {
                guard !isStalled else { throw VideoCopyError.stalled }
                try await Task.sleep(for: .milliseconds(2))
            }
            touch()
        }
    }

    /// Bits per second at which the difference to the original is hard to see: about 5 Mbit/s for 1080p30 in HEVC, 8 in
    /// H.264. More than the original has is never useful; H.264 needs more than HEVC for the same picture.
    private static func bitRate(size: CGSize, frameRate: Double, dataRate: Double, codec: Codec) -> Double {
        var rate = size.width * size.height * min(frameRate, 60) * (codec == .hevc ? 0.08 : 0.13)
        if dataRate > 0 { rate = min(rate, dataRate * (codec == .hevc ? 1 : 1.6)) }
        return max(rate, 200_000)
    }

    /// About how many bytes the small video of this file will have. Only its index is read.
    public static func expectedBytes(of original: URL, codec: Codec) async throws -> Int64 {
        let source = try await Source(url: original)
        return expectedBytes(
            size: source.size, seconds: source.end.seconds, frameRate: source.frameRate, dataRate: source.dataRate,
            codec: codec)
    }

    /// The same for a video that is not on this Mac: `dataRate` is in bits per second, 0 when it is not known.
    public static func expectedBytes(
        size: CGSize, seconds: Double, frameRate: Double, dataRate: Double, codec: Codec
    ) -> Int64 {
        guard size.width >= 2, size.height >= 2, seconds.isFinite, seconds > 0 else { return 0 }
        let picture = bitRate(size: smallSize(of: size), frameRate: frameRate, dataRate: dataRate, codec: codec)
        return Int64((picture + 192_000) / 8 * seconds)
    }

    private static func videoSettings(
        _ source: Source, size: CGSize, codec: Codec, options: Options
    ) -> [String: Any] {
        let rate = bitRate(size: size, frameRate: source.frameRate, dataRate: source.dataRate, codec: codec)
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: Int(rate),
            // A jump in the video never has to decode more than two seconds.
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
            AVVideoExpectedSourceFrameRateKey: Int(source.frameRate.rounded(.up)),
            AVVideoProfileLevelKey: codec == .hevc
                ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : AVVideoProfileLevelH264HighAutoLevel,
        ]
        var settings: [String: Any] = [
            AVVideoCodecKey: codec == .hevc ? AVVideoCodecType.hevc : .h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            // `size` has the right shape already, also for stored pixels that are not square.
            AVVideoScalingModeKey: AVVideoScalingModeResize,
            AVVideoCompressionPropertiesKey: compression,
        ]
        if !options.usesHardwareEncoder {
            settings[AVVideoEncoderSpecificationKey] = [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false,
            ]
        }
        if codec == .h264 {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        }
        return settings
    }

    /// Decoded samples from the reader, and AAC for the writer: one or two channels.
    private static func soundSettings(_ track: AVAssetTrack) async throws -> (samples: [String: Any], sound: [String: Any]) {
        let format = try await track.load(.formatDescriptions).first?.audioStreamBasicDescription
        let channels = (format?.mChannelsPerFrame ?? 2) == 1 ? 1 : 2
        let rate = format?.mSampleRate == 44100 ? 44100 : 48000
        let samples: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let sound: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 96000 * channels,
        ]
        return (samples, sound)
    }

    // MARK: Checking

    /// The boxes at the top of an MP4 (ISO 14496-12) follow each other to the last byte, and the index and the pictures
    /// are among them.
    private static func boxesFillFile(_ url: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: url), let end = try? file.seekToEnd() else { return false }
        defer { try? file.close() }
        var names: Set<String> = [], place: UInt64 = 0
        while place < end {
            guard (try? file.seek(toOffset: place)) != nil, let head = try? file.read(upToCount: 16), head.count >= 8
            else { return false }
            func number(_ bytes: Data) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
            var size = number(head.prefix(4))
            // 1: the size is in the next eight bytes.
            if size == 1, head.count == 16 { size = number(head.suffix(8)) }
            guard size >= 8, size <= end - place else { return false }
            names.insert(String(decoding: head.dropFirst(4).prefix(4), as: UTF8.self))
            place += size
        }
        return names.isSuperset(of: ["ftyp", "moov", "mdat"])
    }

    /// Decodes every frame in `range`; there has to be one.
    private static func decodes(_ asset: AVAsset, _ track: AVAssetTrack, _ range: CMTimeRange) async throws -> Bool {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        // One part reads them, and the watch beside it only stops a reader that hangs.
        nonisolated(unsafe) let frames = reader.outputProvider(for: output)
        nonisolated(unsafe) let hanging = reader
        try reader.start()
        let activity = Activity(), hasFrames = Mutex(false)
        try await sideBySide([{
            while try await frames.next() != nil {
                activity.touch()
                hasFrames.withLock { $0 = true }
            }
        }], activity) { hanging.cancelReading() }
        return hasFrames.withLock { $0 } && reader.status == .completed
    }
}
