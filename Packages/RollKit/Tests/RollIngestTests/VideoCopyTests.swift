import AVFoundation
import CoreVideo
import Foundation
import Synchronization
import VideoToolbox
import XCTest
@testable import RollIngest

/// The small video that plays when the original left the Mac: 1080p at most, upright, with its sound, ready to play from
/// its first byte; and a cut file is never taken for a good one.
///
/// Small clips of a few seconds, one after the other, and encoded on the processor: a fault in the driver of the hardware
/// encoder stops the whole Mac. Only `testHardwareEncoderMakesTheSameKindOfVideo` uses that one. What happens when an
/// encoder hangs is tested with parts that stand in for it.
final class VideoCopyTests: XCTestCase {
    // MARK: Material

    private struct Clip {
        var width = 640, height = 360
        var frames = 30
        var codec = AVVideoCodecType.h264
        var transform = CGAffineTransform.identity
        /// Channels of the sound; 0: no sound.
        var channels = 0
        /// HLG with Rec. 2020 primaries, 10 bits.
        var isHDR = false
        /// The place and the camera in the file, as a phone writes them.
        var facts: [AVMetadataIdentifier: String] = [:]
        /// When each frame starts, in seconds; nil: 30 frames a second.
        var times: [Double]?
        /// Nil: as long as the frames.
        var soundSeconds: Double?
    }

    /// A clip of 30 frames a second: grey that gets lighter, a red block in the top left corner, white, blue and skin
    /// along the bottom, and a tone.
    private func make(_ clip: Clip, _ name: String = "clip.mov") async throws -> URL {
        let url = try makeTemporaryDirectory(self).appendingPathComponent(name)
        let writer = try AVAssetWriter(url: url, fileType: .mov)
        writer.metadata = clip.facts.map { identifier, value in
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            item.value = value as NSString
            return item
        }
        var settings: [String: Any] = [
            AVVideoCodecKey: clip.codec, AVVideoWidthKey: clip.width, AVVideoHeightKey: clip.height,
            AVVideoEncoderSpecificationKey: [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false,
            ],
        ]
        if clip.isHDR {
            settings[AVVideoCompressionPropertiesKey] = [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel]
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.transform = clip.transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: clip.width, kCVPixelBufferHeightKey as String: clip.height,
        ])
        writer.add(video)
        let rate = 48000
        var sound: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: clip.channels,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        if clip.channels == 4 {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_Quadraphonic
            sound[AVChannelLayoutKey] = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        }
        let audio = clip.channels == 0 ? nil : AVAssetWriterInput(mediaType: .audio, outputSettings: sound)
        if let audio { writer.add(audio) }
        // Otherwise each input waits for samples of the other one.
        for input in writer.inputs { input.expectsMediaDataInRealTime = true }
        XCTAssertTrue(writer.startWriting(), "\(String(describing: writer.error))")
        writer.startSession(atSourceTime: .zero)
        let frames = clip.times?.count ?? clip.frames
        let parts = clip.soundSeconds.map { Int($0 * 30) } ?? frames
        for frame in 0..<max(frames, parts) {
            if frame < frames {
                let buffer = try picture(clip, frame: frame, pool: XCTUnwrap(adaptor.pixelBufferPool))
                while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
                let time = clip.times.map { CMTime(seconds: $0[frame], preferredTimescale: 600) }
                adaptor.append(buffer, withPresentationTime: time ?? CMTime(value: CMTimeValue(frame), timescale: 30))
                if frame == frames - 1 { video.markAsFinished() }
            }
            if let audio, frame < parts {
                while !audio.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
                XCTAssertTrue(audio.append(try tone(from: frame * rate / 30, count: rate / 30, rate: rate, channels: clip.channels)))
            }
        }
        audio?.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }

    private func picture(_ clip: Clip, frame: Int, pool: CVPixelBufferPool) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        let buffer = try XCTUnwrap(made)
        if clip.isHDR {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let row = CVPixelBufferGetBytesPerRow(buffer), base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        memset(base, Int32(60 + frame % 90), row * clip.height)
        func fill(_ colour: UInt32, x: Range<Int>, y: Range<Int>) {
            var pattern = colour.littleEndian
            for y in y { memset_pattern4(base + y * row + x.lowerBound * 4, &pattern, x.count * 4) }
        }
        let (w, h) = (clip.width / 4, clip.height / 4)
        fill(0xFFC8_1414, x: 0..<w, y: 0..<h)
        fill(0xFFF0_F0F0, x: 0..<w, y: (3 * h)..<(4 * h))
        fill(0xFF20_60C0, x: w..<(2 * w), y: (3 * h)..<(4 * h))
        fill(0xFFD0_A080, x: (2 * w)..<(3 * w), y: (3 * h)..<(4 * h))
        return buffer
    }

    private func tone(from start: Int, count: Int, rate: Int, channels: Int) throws -> CMSampleBuffer {
        let step = 2 * Double.pi * 440 / Double(rate)
        var samples: [Int16] = []
        for index in start..<(start + count) {
            samples += [Int16](repeating: Int16(8000 * sin(Double(index) * step)), count: channels)
        }
        var layout = AudioStreamBasicDescription(
            mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: UInt32(2 * channels),
            mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * channels), mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &layout, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &format)
        var block: CMBlockBuffer?
        let size = samples.count * 2
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block)
        CMBlockBufferReplaceDataBytes(with: samples, blockBuffer: try XCTUnwrap(block), offsetIntoDestination: 0, dataLength: size)
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: try XCTUnwrap(block), formatDescription: try XCTUnwrap(format), sampleCount: count,
            presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(rate)), packetDescriptions: nil,
            sampleBufferOut: &sample)
        return try XCTUnwrap(sample)
    }

    private struct Facts {
        var size: CGSize
        var codec: FourCharCode
        var transform: CGAffineTransform
        var duration: Double
        var soundTracks: Int
        var transfer: String?
        var bits: Int?
    }

    private func facts(_ url: URL) async throws -> Facts {
        let asset = AVURLAsset(url: url)
        let found = try await asset.loadTracks(withMediaType: .video).first
        let track = try XCTUnwrap(found)
        let (size, transform, formats) = try await track.load(.naturalSize, .preferredTransform, .formatDescriptions)
        let format = try XCTUnwrap(formats.first)
        return Facts(
            size: size, codec: CMFormatDescriptionGetMediaSubType(format), transform: transform,
            duration: try await asset.load(.duration).seconds,
            soundTracks: try await asset.loadTracks(withMediaType: .audio).count,
            transfer: CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
            bits: CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int)
    }

    private func target(_ name: String = "small.mp4") throws -> URL {
        try makeTemporaryDirectory(self).appendingPathComponent(name)
    }

    /// Makes the small video on the processor. Gives back the hash of the original.
    @discardableResult
    private static func write(
        from original: URL, to small: URL, codec: VideoCopy.Codec, shortEdge: Double = VideoCopy.shortEdge,
        progress: @escaping @Sendable (Double) -> Void = { _ in }, onFinish: @escaping @Sendable () -> Void = {}
    ) async throws -> String {
        let hash = try contentHash(of: original)
        try await VideoCopy.write(
            from: original, contentHash: hash, to: small, codec: codec,
            options: VideoCopy.Options(shortEdge: shortEdge, usesHardwareEncoder: false, onFinish: onFinish), progress: progress)
        return hash
    }

    /// Waits for something that comes soon. A test that waits for ever would have to be killed, maybe while it encodes.
    private static func until(_ what: String, _ isTrue: () -> Bool) async throws {
        struct NeverCame: Error { var what: String }
        let start = ContinuousClock.now
        while !isTrue() {
            guard ContinuousClock.now - start < .seconds(20) else { throw NeverCame(what: what) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// The colour of the frame at one second, at a place from 0 to 1 from the top left.
    private func colour(_ url: URL, x: Double, y: Double) async throws -> (red: Int, green: Int, blue: Int) {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        let image = try await generator.image(at: CMTime(value: 1, timescale: 2)).image
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let width = Double(image.width), height = Double(image.height)
        context.draw(image, in: CGRect(x: -x * width, y: -(1 - y) * height, width: width, height: height))
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    // MARK: The picture and the sound

    func testLargerVideoIsReduced() async throws {
        let original = try await make(Clip(width: 1280, height: 720, frames: 45, codec: .hevc, channels: 2))
        for (codec, type) in [(VideoCopy.Codec.hevc, kCMVideoCodecType_HEVC), (.h264, kCMVideoCodecType_H264)] {
            let small = try target()
            let steps = Mutex<[Double]>([])
            let hash = try await Self.write(from: original, to: small, codec: codec, shortEdge: 360) { step in
                steps.withLock { $0.append(step) }
            }
            let facts = try await facts(small)
            XCTAssertEqual(facts.size, CGSize(width: 640, height: 360))
            XCTAssertEqual(facts.codec, type)
            XCTAssertEqual(facts.duration, 1.5, accuracy: 0.05)
            XCTAssertEqual(facts.soundTracks, 1)
            let good = await VideoCopy.check(small, contentHash: hash)
            XCTAssertTrue(good)
            let seen = steps.withLock { $0 }
            XCTAssertEqual(seen, seen.sorted())
            XCTAssertEqual(seen.last, 1)
            XCTAssertGreaterThan(seen.count, 3)
        }
    }

    func testShortEdgeCountsAndNothingIsEnlarged() {
        // 16:9, 3:2 (open gate), a clip stored upright, a small one, and one with an odd number of pixels.
        for (width, height, wanted) in [
            (3840, 2160, CGSize(width: 1920, height: 1080)), (2976, 1984, CGSize(width: 1620, height: 1080)),
            (1440, 2560, CGSize(width: 1080, height: 1920)), (640, 360, CGSize(width: 640, height: 360)),
            (853, 480, CGSize(width: 854, height: 480)),
        ] {
            XCTAssertEqual(VideoCopy.smallSize(of: CGSize(width: width, height: height)), wanted)
        }
    }

    /// The only test with the encoder that the app uses.
    func testHardwareEncoderMakesTheSameKindOfVideo() async throws {
        let original = try await make(Clip(width: 640, height: 360, frames: 30, channels: 2))
        let small = try target(), hash = try contentHash(of: original)
        try await VideoCopy.write(from: original, contentHash: hash, to: small, codec: .hevc) { _ in }
        let facts = try await facts(small)
        XCTAssertEqual(facts.size, CGSize(width: 640, height: 360))
        XCTAssertEqual(facts.codec, kCMVideoCodecType_HEVC)
        XCTAssertEqual(facts.bits, 10)
        let good = await VideoCopy.check(small, contentHash: hash)
        XCTAssertTrue(good)
    }

    func testTurnedPhoneVideoStaysUpright() async throws {
        // A phone held upright: stored lying down, with a quarter turn clockwise.
        let turn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 720, ty: 0)
        let original = try await make(Clip(width: 1280, height: 720, frames: 20, transform: turn))
        let small = try target()
        try await Self.write(from: original, to: small, codec: .hevc, shortEdge: 360)
        let facts = try await facts(small)
        XCTAssertEqual(facts.size, CGSize(width: 640, height: 360))
        XCTAssertEqual(facts.transform, CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0))
        // The block of the top left corner is at the top right after the turn, in both.
        for url in [original, small] {
            let corner = try await colour(url, x: 0.9, y: 0.1), other = try await colour(url, x: 0.1, y: 0.1)
            XCTAssertGreaterThan(corner.red, corner.green + 80)
            XCTAssertLessThan(abs(other.red - other.green), 12)
        }
    }

    func testSoundIsKept() async throws {
        for (channels, wanted) in [(1, 1), (2, 2), (4, 2)] {
            let original = try await make(Clip(frames: 30, channels: channels))
            let small = try target()
            try await Self.write(from: original, to: small, codec: .h264)
            let asset = AVURLAsset(url: small)
            let found = try await asset.loadTracks(withMediaType: .audio)
            let track = try XCTUnwrap(found.first)
            let format = try await track.load(.formatDescriptions)[0]
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kAudioFormatMPEG4AAC)
            XCTAssertEqual(Int(try XCTUnwrap(format.audioStreamBasicDescription).mChannelsPerFrame), wanted)
            // The tone is there, not silence.
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ])
            reader.add(output)
            reader.startReading()
            var loudest = 0, samples = 0
            while let buffer = output.copyNextSampleBuffer(), let data = try buffer.dataBuffer?.dataBytes() {
                data.withUnsafeBytes { for value in $0.bindMemory(to: Int16.self) { loudest = max(loudest, abs(Int(value))) } }
                samples += buffer.numSamples
            }
            XCTAssertEqual(Double(samples) / 48000, 1, accuracy: 0.1)
            XCTAssertGreaterThan(loudest, 3000, "\(channels) channels")
        }
    }

    func testHDRStaysHDRInHEVCAndIsConvertedForH264() async throws {
        let original = try await make(Clip(width: 1280, height: 720, frames: 20, codec: .hevc, isHDR: true))
        let source = try await facts(original)
        XCTAssertEqual(source.transfer, AVVideoTransferFunction_ITU_R_2100_HLG)
        let hevc = try target("a.mp4"), h264 = try target("b.mp4")
        try await Self.write(from: original, to: hevc, codec: .hevc)
        try await Self.write(from: original, to: h264, codec: .h264)
        let kept = try await facts(hevc), converted = try await facts(h264)
        XCTAssertEqual(kept.transfer, AVVideoTransferFunction_ITU_R_2100_HLG)
        XCTAssertEqual(kept.bits, 10)
        // An 8-bit file for everybody: normal range, or old players show it pale.
        XCTAssertEqual(converted.transfer, AVVideoTransferFunction_ITU_R_709_2)
    }

    func testColoursStayAsTheyWere() async throws {
        for isHDR in [false, true] {
            let original = try await make(Clip(width: 1280, height: 720, frames: 20, codec: .hevc, isHDR: isHDR))
            // Steps of 256, as macOS shows both. H.264 of HDR is a real conversion, a little lighter than Apple's own.
            for (codec, limit) in [(VideoCopy.Codec.hevc, 3), (.h264, isHDR ? 16 : 8)] {
                let small = try target()
                try await Self.write(from: original, to: small, codec: codec)
                for (x, y) in [(0.12, 0.12), (0.12, 0.88), (0.37, 0.88), (0.62, 0.88), (0.9, 0.5)] {
                    let a = try await colour(original, x: x, y: y), b = try await colour(small, x: x, y: y)
                    let most = max(abs(a.red - b.red), abs(a.green - b.green), abs(a.blue - b.blue))
                    XCTAssertLessThanOrEqual(most, limit, "HDR \(isHDR), \(codec): \(a) became \(b)")
                }
            }
        }
    }

    /// When every frame starts, in seconds.
    private func frameTimes(_ url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let found = try await asset.loadTracks(withMediaType: .video).first
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(found), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        reader.add(output)
        reader.startReading()
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() { times.append(sample.presentationTimeStamp.seconds) }
        XCTAssertEqual(reader.status, .completed)
        return times
    }

    func testEveryFrameKeepsItsTime() async throws {
        let second: [Double] = (0..<30).map { Double($0) / 30 }
        let later: [Double] = second.map { $0 + 7 }
        var uneven: [Double] = (0..<60).map { Double($0) / 30 }
        for index in stride(from: 0, to: 60, by: 3) { uneven[index] += 0.01 }
        let clips: [(name: String, clip: Clip)] = [
            ("even", Clip(frames: 75, channels: 1)),
            // A phone skips frames in the dark, and a pause can be long. This one also starts a little late.
            ("uneven", Clip(times: uneven, soundSeconds: 2)),
            ("a pause of six seconds", Clip(channels: 1, times: second + later, soundSeconds: 8)),
            ("a slow end", Clip(channels: 1, times: second + [5, 9], soundSeconds: 9)),
        ]
        for (name, clip) in clips {
            let original = try await make(clip)
            for codec in [VideoCopy.Codec.hevc, .h264] {
                let small = try target()
                try await Self.write(from: original, to: small, codec: codec)
                let before = try await frameTimes(original), after = try await frameTimes(small)
                // The system puts a black frame before a video that starts late.
                let late = (clip.times?.first ?? 0) > 0 ? 1 : 0
                XCTAssertEqual(before.count, (clip.times?.count ?? clip.frames) + late, name)
                XCTAssertEqual(after.count, before.count, "\(name), \(codec)")
                for (a, b) in zip(before, after) { XCTAssertEqual(a, b, accuracy: 0.002, "\(name), \(codec)") }
            }
        }
    }

    func testSoundCanBeLongerOrShorterThanThePicture() async throws {
        for seconds in [5.0, 0.5] {
            let original = try await make(Clip(frames: 60, channels: 2, soundSeconds: seconds))
            let small = try target()
            try await Self.write(from: original, to: small, codec: .hevc)
            let asset = AVURLAsset(url: small)
            for (type, wanted) in [(AVMediaType.video, 2), (.audio, seconds)] {
                let track = try await asset.loadTracks(withMediaType: type).first
                let range = try await XCTUnwrap(track).load(.timeRange)
                XCTAssertEqual(range.end.seconds, wanted, accuracy: 0.1, "sound of \(seconds) s, \(type.rawValue)")
            }
        }
    }

    func testFixtureClips() async throws {
        for url in [Fixtures.h264Clip, Fixtures.hevcClip] {
            let original = try Fixtures.require(url)
            let small = try target()
            let hash = try await Self.write(from: original, to: small, codec: .hevc)
            let before = try await facts(original), after = try await facts(small)
            XCTAssertEqual(after.size, before.size)
            XCTAssertEqual(after.duration, before.duration, accuracy: 0.1)
            let good = await VideoCopy.check(small, contentHash: hash)
            XCTAssertTrue(good)
        }
    }

    // MARK: The file

    /// The names of the boxes at the top of the file, in order.
    private func boxes(_ url: URL) throws -> [String] {
        let data = try Data(contentsOf: url)
        var names: [String] = [], place = 0
        while place + 8 <= data.count {
            var size = Int(data[place..<(place + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            // 1: the size is in the eight bytes after the name.
            if size == 1 { size = data[(place + 8)..<(place + 16)].reduce(0) { $0 << 8 | Int($1) } }
            names.append(String(decoding: data[(place + 4)..<(place + 8)], as: UTF8.self))
            guard size >= 8 else { break }
            place += size
        }
        return names
    }

    func testFileStartsAtOnceAndTellsNoPlace() async throws {
        let place = "+59.4370+024.7536/", camera = "Phone of Someone"
        let original = try await make(Clip(frames: 60, channels: 2, facts: [
            .quickTimeMetadataLocationISO6709: place, .quickTimeMetadataModel: camera,
        ]))
        let before = try Data(contentsOf: original)
        XCTAssertNotNil(before.range(of: Data(place.utf8)))
        XCTAssertNotNil(before.range(of: Data(camera.utf8)))
        let folder = try makeTemporaryDirectory(self), small = folder.appendingPathComponent("1.mp4")
        try await Self.write(from: original, to: small, codec: .hevc)
        let names = try boxes(small)
        XCTAssertLessThan(try XCTUnwrap(names.firstIndex(of: "moov")), try XCTUnwrap(names.firstIndex(of: "mdat")))
        let metadata = try await AVURLAsset(url: small).load(.metadata)
        XCTAssertTrue(metadata.isEmpty, "\(metadata)")
        let after = try Data(contentsOf: small)
        for secret in [place, camera] { XCTAssertNil(after.range(of: Data(secret.utf8)), secret) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["1.mp4"])
    }

    func testCheckKnowsWhoseVideoItIs() async throws {
        let original = try await make(Clip(frames: 30))
        let mine = try target("mine.mp4"), shared = try target("shared.mp4")
        let hash = try await Self.write(from: original, to: mine, codec: .hevc)
        try await VideoCopy.write(
            from: original, contentHash: nil, to: shared, codec: .h264, options: VideoCopy.Options(usesHardwareEncoder: false)
        ) { _ in }
        for (file, asked, wanted) in [(mine, hash, true), (mine, "other", false), (mine, nil, false),
                                      (shared, nil, true), (shared, hash, false)] as [(URL, String?, Bool)] {
            let result = await VideoCopy.check(file, contentHash: asked)
            XCTAssertEqual(result, wanted, "\(file.lastPathComponent) asked for \(asked ?? "nothing")")
        }
        // The file for a link says nothing about the original; the player finds a normal MP4 with one box more.
        XCTAssertNotNil(try Data(contentsOf: mine).range(of: Data(hash.utf8)))
        XCTAssertNil(try Data(contentsOf: shared).range(of: Data(hash.utf8)))
        XCTAssertNil(try Data(contentsOf: shared).range(of: Data("contentHash".utf8)))
        XCTAssertEqual(try boxes(shared).last, "uuid")
        // Any other video is no small video.
        let foreign = await VideoCopy.check(original, contentHash: nil)
        XCTAssertFalse(foreign)
    }

    func testVideoFromANewerAppIsNotRead() async throws {
        let original = try await make(Clip(frames: 30))
        let small = try target()
        let hash = try await Self.write(from: original, to: small, codec: .hevc)
        let data = try Data(contentsOf: small)
        let size = Int(data.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        for (version, wanted) in [(VideoCopy.version, true), (VideoCopy.version + 1, false)] {
            try data.prefix(data.count - size).write(to: small)
            let info = VideoCopy.Info(version: version, contentHash: hash)
            try VideoCopy.seal.close(small, payload: JSONEncoder().encode(info))
            let result = await VideoCopy.check(small, contentHash: hash)
            XCTAssertEqual(result, wanted, "version \(version)")
        }
    }

    func testCheckNoticesEveryDamage() async throws {
        let original = try await make(Clip(frames: 60))
        let small = try target()
        let hash = try await Self.write(from: original, to: small, codec: .hevc)
        let good = try Data(contentsOf: small)
        let seal = Int(good.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        func assertDamaged(_ data: Data, _ what: String) async throws {
            try data.write(to: small)
            let result = await VideoCopy.check(small, contentHash: hash)
            XCTAssertFalse(result, what)
        }
        // Also cut exactly before the seal: a whole MP4, but nobody knows whose.
        for count in [0, 5, good.count / 2, good.count - seal, good.count - 1] {
            try await assertDamaged(good.prefix(count), "cut to \(count) of \(good.count)")
        }
        try await assertDamaged(good + Data([0]), "one byte more")
        // One changed byte in a frame that nothing decodes, or anywhere else.
        for part in stride(from: 0.02, to: 1, by: 0.07) {
            var changed = good
            changed[Int(part * Double(good.count))] ^= 0x01
            try await assertDamaged(changed, "a byte at \(part) changed")
        }
        // The right length, but nothing in the second half (a disk that lost power).
        var hollow = good
        hollow.replaceSubrange((good.count / 2)..., with: Data(count: good.count - good.count / 2))
        try await assertDamaged(hollow, "hollow")
        try FileManager.default.removeItem(at: small)
        let missing = await VideoCopy.check(small, contentHash: hash)
        XCTAssertFalse(missing)
        try good.write(to: small)
        let result = await VideoCopy.check(small, contentHash: hash)
        XCTAssertTrue(result)
    }

    // MARK: Writing

    func testFileThatIsNoVideoThrowsAndLeavesTheOlderFile() async throws {
        let folder = try makeTemporaryDirectory(self), small = folder.appendingPathComponent("1.mp4")
        try Data("older".utf8).write(to: small)
        let text = try makeTemporaryDirectory(self).appendingPathComponent("clip.mov")
        try Data("not a video".utf8).write(to: text)
        let whole = try await make(Clip(width: 1280, height: 720, frames: 60))
        // Cut in the picture data: the index of a camera file is at its end, so nothing opens.
        let cut = try makeTemporaryDirectory(self).appendingPathComponent("cut.mov")
        let data = try Data(contentsOf: whole)
        try data.prefix(data.count / 2).write(to: cut)
        for original in [text, cut, text.appendingPathExtension("gone")] {
            do {
                try await Self.write(from: original, to: small, codec: .hevc)
                XCTFail("\(original.lastPathComponent) made a video")
            } catch {
                XCTAssertFalse(error is OriginalDamagedError, "the file is what the catalog knows")
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["1.mp4"])
        XCTAssertEqual(try Data(contentsOf: small), Data("older".utf8))
    }

    func testDamagedOriginalNeverGivesAShorterVideo() async throws {
        // The index is at the start here and whole, so the file opens; the pictures behind it are not all there. The hash is
        // that of the damaged file: the encoder has to notice by itself (a shared link has no hash).
        let clip = try await make(Clip(width: 1280, height: 720, frames: 90, channels: 2))
        let folder = try makeTemporaryDirectory(self), whole = folder.appendingPathComponent("whole.mp4")
        try await Self.write(from: clip, to: whole, codec: .h264)
        let data = try Data(contentsOf: whole)
        var hollow = data
        hollow.replaceSubrange((data.count / 2)..<(data.count * 3 / 4), with: Data(count: data.count * 3 / 4 - data.count / 2))
        for (name, bytes) in [("cut", data.prefix(data.count * 2 / 3)), ("hollow", hollow)] {
            let damaged = try makeTemporaryDirectory(self).appendingPathComponent("damaged.mp4")
            try bytes.write(to: damaged)
            let small = folder.appendingPathComponent("\(name).mp4")
            do {
                try await Self.write(from: damaged, to: small, codec: .hevc)
                let length = try await facts(small).duration
                XCTFail("\(name): made a video of \(length) s")
            } catch {
                print("VideoCopy, \(name) original: \(error)")
                XCTAssertFalse(error is OriginalDamagedError)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: small.path))
        }
    }

    func testOriginalWithAnotherHashMakesNoVideo() async throws {
        let original = try await make(Clip(frames: 60, channels: 2))
        let good = try Data(contentsOf: original), hash = try contentHash(of: original)
        var changed = good
        changed[good.count * 5 / 8] ^= 0x01
        let folder = try makeTemporaryDirectory(self), small = folder.appendingPathComponent("1.mp4")
        for (name, bytes, asked) in [
            ("one byte changed", changed, hash), ("cut to 60 %", good.prefix(good.count * 6 / 10), hash),
            ("wrong hash", good, String(repeating: "0", count: 64)),
        ] {
            let file = try makeTemporaryDirectory(self).appendingPathComponent("clip.mov")
            try bytes.write(to: file)
            let steps = Mutex(0)
            do {
                try await VideoCopy.write(
                    from: file, contentHash: asked, to: small, codec: .hevc, options: VideoCopy.Options(usesHardwareEncoder: false)
                ) { _ in steps.withLock { $0 += 1 } }
                XCTFail("\(name) made a video")
            } catch {
                XCTAssertEqual(error as? OriginalDamagedError, OriginalDamagedError(path: file.path), name)
            }
            XCTAssertEqual(steps.withLock { $0 }, 0, "\(name): found before the encoder starts")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], name)
        }
    }

    // MARK: One encode, and how it ends

    /// Stands in for AVFoundation. `answers` false: the reader never gives a sample, or the file is never finished.
    private final class Stand: Sendable {
        private struct State {
            var waiting: [CheckedContinuation<Void, Never>] = []
            var isFreed = false
            var events: [String] = []
        }
        private let state = Mutex(State())

        var events: [String] { state.withLock { $0.events } }
        func note(_ event: String) { state.withLock { $0.events.append(event) } }

        /// Hears no cancel. Only `free` ends it, or the end of the test's patience.
        func hang() async {
            Task {
                try await Task.sleep(for: .seconds(20))
                self.free()
            }
            await withCheckedContinuation { waiting in
                let isFreed = state.withLock { state in
                    if !state.isFreed { state.waiting.append(waiting) }
                    return state.isFreed
                }
                if isFreed { waiting.resume() }
            }
        }

        func free() {
            let waiting = state.withLock { state in
                state.isFreed = true
                defer { state.waiting = [] }
                return state.waiting
            }
            for one in waiting { one.resume() }
        }

        func encode(
            _ tracks: [@Sendable () async throws -> Void], finishes: Bool = true, onFinish: @escaping () -> Void = {}
        ) -> VideoCopy.Encode {
            VideoCopy.Encode(
                start: { self.note("start") }, tracks: tracks,
                stopReading: {
                    self.note("stop reading")
                    self.free()
                },
                finish: { done in
                    self.note("finish")
                    onFinish()
                    if finishes { done() }
                },
                stopWriting: {
                    // An encoder that needs a while to stop.
                    Thread.sleep(forTimeInterval: 0.05)
                    self.note("encoder stopped")
                })
        }
    }

    func testAGoodEncodeIsNotStopped() async throws {
        let stand = Stand(), activity = VideoCopy.Activity(limit: .seconds(20))
        try await stand.encode([{ stand.note("track") }]).run(activity)
        XCTAssertEqual(stand.events, ["start", "track", "finish"])
    }

    func testAReaderThatGivesNothingEndsWithAnError() async throws {
        let stand = Stand(), start = ContinuousClock.now
        do {
            try await stand.encode([{ await stand.hang() }]).run(VideoCopy.Activity(limit: .milliseconds(100)))
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? VideoCopyError, .stalled)
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
        XCTAssertFalse(stand.events.contains("finish"))
        XCTAssertEqual(stand.events.last, "encoder stopped")
    }

    func testAFileThatIsNeverFinishedEndsWithAnError() async throws {
        let stand = Stand(), start = ContinuousClock.now
        do {
            try await stand.encode([{}], finishes: false).run(VideoCopy.Activity(limit: .milliseconds(100)))
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? VideoCopyError, .stalled)
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
        XCTAssertEqual(stand.events, ["start", "finish", "stop reading", "encoder stopped"])
    }

    /// Whenever the cancel comes, and whatever goes wrong: the encoder has stopped before `run` returns.
    func testEveryEarlyEndWaitsForTheEncoder() async throws {
        struct Broken: Error {}
        let far = VideoCopy.Activity(limit: .seconds(20))
        // An error of one track. The other one would go on for long.
        var stand = Stand()
        do {
            try await stand.encode([{ try await Task.sleep(for: .seconds(30)) }, { throw Broken() }]).run(far)
            XCTFail("no error")
        } catch {
            XCTAssertTrue(error is Broken, "\(error)")
        }
        XCTAssertEqual(stand.events, ["start", "stop reading", "encoder stopped"])

        // A cancel while the samples move.
        stand = Stand()
        let moving = Task { [stand] in
            try await stand.encode([{
                stand.note("track")
                try await Task.sleep(for: .seconds(30))
            }]).run(far)
        }
        try await Self.until("a track") { stand.events.count == 2 }
        moving.cancel()
        let first = await moving.result
        XCTAssertThrowsError(try first.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(stand.events, ["start", "track", "stop reading", "encoder stopped"])

        // A cancel while the file is finished.
        stand = Stand()
        let finishing = Task { [stand] in try await stand.encode([{}], finishes: false).run(far) }
        try await Self.until("the finish") { stand.events.contains("finish") }
        finishing.cancel()
        let second = await finishing.result
        XCTAssertThrowsError(try second.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(stand.events, ["start", "finish", "stop reading", "encoder stopped"])
    }

    func testOneTrackMayWaitWhileAnotherOneMoves() async throws {
        do {
            try await VideoCopy.Activity(limit: .milliseconds(50)).wait { false }
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? VideoCopyError, .stalled)
        }

        // One track waits longer than the limit while the other one moves: no error.
        let activity = VideoCopy.Activity(limit: .milliseconds(1500))
        let moving = Mutex(true)
        try await VideoCopy.sideBySide([
            { try await activity.wait { moving.withLock { !$0 } } },
            {
                for _ in 0..<30 {
                    try await Task.sleep(for: .milliseconds(100))
                    activity.touch()
                }
                moving.withLock { $0 = false }
            },
        ], activity) { XCTFail("stopped") }
    }

    func testOnlyOneVideoIsMadeAtATime() async throws {
        let original = try await make(Clip(frames: 30))
        let folder = try makeTemporaryDirectory(self)
        // Somebody else encodes.
        try await VideoCopy.turn.take()
        let steps = Mutex(0)
        let tasks = [1, 2].map { number in
            Task { @Sendable in
                _ = try await Self.write(from: original, to: folder.appendingPathComponent("\(number).mp4"), codec: .hevc) { _ in
                    steps.withLock { $0 += 1 }
                }
            }
        }
        try await Self.until("a line of two") { VideoCopy.turn.waiting == 2 }
        // One of the two gives up while it waits: at once.
        tasks[0].cancel()
        let cancelled = await tasks[0].result
        XCTAssertThrowsError(try cancelled.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(VideoCopy.turn.waiting, 1)
        XCTAssertEqual(steps.withLock { $0 }, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])

        VideoCopy.turn.give()
        try await tasks[1].value
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["2.mp4"])
        // An error gives the turn back too.
        do {
            try await Self.write(from: folder, to: folder.appendingPathComponent("3.mp4"), codec: .hevc)
            XCTFail("a folder made a video")
        } catch {}
        try await VideoCopy.turn.take()
        VideoCopy.turn.give()
    }

    func testTurnsComeInOrderAndNeverTwoAtOnce() async throws {
        let turn = OneAtATime(), state = Mutex((now: 0, most: 0, order: [Int]()))
        try await turn.take()
        var tasks: [Task<Void, any Error>] = []
        for number in 0..<8 {
            tasks.append(Task { @Sendable in
                try await turn.take()
                defer { turn.give() }
                state.withLock {
                    $0.now += 1
                    $0.most = max($0.most, $0.now)
                    $0.order.append(number)
                }
                try await Task.sleep(for: .milliseconds(5))
                state.withLock { $0.now -= 1 }
            })
            try await Self.until("number \(number) in the line") { turn.waiting == number + 1 }
        }
        tasks[3].cancel()
        turn.give()
        for (number, task) in tasks.enumerated() where number != 3 { try await task.value }
        XCTAssertEqual(state.withLock { $0.most }, 1)
        XCTAssertEqual(state.withLock { $0.order }, [0, 1, 2, 4, 5, 6, 7])
    }

    /// The end of the process waits for the video that is being encoded, and no other one begins after it. A stand-in encodes.
    func testTheEndWaitsForTheEncoderAndKeepsIt() async throws {
        let turn = OneAtATime(), isEncoding = Mutex(true)
        try await turn.take()
        let end = Task { @Sendable in
            await VideoCopy.endForGood(turn)
            return isEncoding.withLock { $0 }
        }
        try await Self.until("the end in the line") { turn.waiting == 1 }
        try await Task.sleep(for: .milliseconds(50))
        isEncoding.withLock { $0 = false }
        turn.give()
        let ended = await end.value
        XCTAssertFalse(ended, "the process ended in the middle of a video")
        let next = Task { @Sendable in try await turn.take() }
        try await Self.until("the next video in the line") { turn.waiting == 1 }
        next.cancel()
        let began = await next.result
        XCTAssertThrowsError(try began.get(), "a video began after the end")
    }

    /// What a caller saves before the encoder starts belongs to its own video, not to the one that is being encoded. Nothing
    /// is encoded here.
    func testTheBeginIsSaidWithTheTurnAndBeforeTheEncoder() async throws {
        struct Stop: Error {}
        let folder = try makeTemporaryDirectory(self), small = folder.appendingPathComponent("1.mp4"), begun = Mutex(0)
        let original = try Fixtures.require(Fixtures.h264Clip)
        try await VideoCopy.turn.take()
        let write = Task { @Sendable in
            try await VideoCopy.write(from: original, contentHash: nil, to: small, codec: .h264, willEncode: {
                begun.withLock { $0 += 1 }
                throw Stop()
            }, progress: { _ in })
        }
        do {
            defer { VideoCopy.turn.give() }
            try await Self.until("the video in the line") { VideoCopy.turn.waiting == 1 }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(begun.withLock { $0 }, 0)
        }
        let result = await write.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is Stop) }
        XCTAssertEqual(begun.withLock { $0 }, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(VideoCopy.turn.waiting, 0)
    }

    func testCancelWhileTheFileIsFinishedLeavesNothing() async throws {
        let original = try await make(Clip(frames: 60, channels: 2))
        let folder = try makeTemporaryDirectory(self), small = folder.appendingPathComponent("1.mp4")
        let isFinishing = Mutex(false)
        let task = Task { @Sendable in
            _ = try await Self.write(from: original, to: small, codec: .hevc, onFinish: {
                isFinishing.withLock { $0 = true }
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        let result = await task.result
        XCTAssertTrue(isFinishing.withLock { $0 })
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        // The next video finds the encoder free.
        try await Self.write(from: original, to: small, codec: .hevc)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["1.mp4"])
    }

    func testCancelledWriteLeavesNothing() async throws {
        let original = try await make(Clip(width: 1280, height: 720, frames: 90, channels: 2))
        let folder = try makeTemporaryDirectory(self), small = folder.appendingPathComponent("1.mp4")
        for limit in [0.0, 0.3, 0.8] {
            let reached = AsyncStream<Void>.makeStream()
            let task = Task { @Sendable in
                _ = try await Self.write(from: original, to: small, codec: .hevc) { if $0 >= limit { reached.continuation.yield() } }
            }
            if limit > 0 { for await _ in reached.stream { break } }
            task.cancel()
            let cancelled = ContinuousClock.now
            defer { print("VideoCopy timings: cancel at \(limit) took \(ContinuousClock.now - cancelled)") }
            do {
                try await task.value
                XCTFail("finished after a cancel at \(limit)")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "at \(limit)")
        }
    }
}
