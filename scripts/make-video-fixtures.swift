// Writes small synthetic video fixtures with AVAssetWriter.
// Usage: make-video-fixtures <output.mov|output.mp4> <hevc|h264> [seconds]
import AVFoundation
import CoreVideo
import Foundation

let arguments = CommandLine.arguments
guard arguments.count >= 3, ["hevc", "h264"].contains(arguments[2]) else {
    FileHandle.standardError.write(Data("usage: make-video-fixtures <output> <hevc|h264> [seconds]\n".utf8))
    exit(64)
}
let output = URL(fileURLWithPath: arguments[1])
let codec: AVVideoCodecType = arguments[2] == "hevc" ? .hevc : .h264
let seconds = arguments.count > 3 ? Int(arguments[3]) ?? 3 : 3
let fileType: AVFileType = output.pathExtension.lowercased() == "mp4" ? .mp4 : .mov
let width = 320
let height = 240
let fps: Int32 = 30

try? FileManager.default.removeItem(at: output)
let writer = try AVAssetWriter(outputURL: output, fileType: fileType)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: codec,
    AVVideoWidthKey: width,
    AVVideoHeightKey: height,
])
input.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: width,
    kCVPixelBufferHeightKey as String: height,
])
writer.add(input)
guard writer.startWriting() else {
    FileHandle.standardError.write(Data("cannot start writing: \(String(describing: writer.error))\n".utf8))
    exit(1)
}
writer.startSession(atSourceTime: .zero)

let frameCount = seconds * Int(fps)
for frame in 0..<frameCount {
    while !input.isReadyForMoreMediaData { usleep(1000) }
    guard let pool = adaptor.pixelBufferPool else { exit(1) }
    var buffer: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
    guard let buffer else { exit(1) }
    CVPixelBufferLockBaseAddress(buffer, [])
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
    // A grey ramp that moves one column per frame, so every frame differs.
    for y in 0..<height {
        for x in 0..<width {
            let value = UInt8(truncatingIfNeeded: (x + y + frame * 4) & 0xFF)
            let pixel = base + y * rowBytes + x * 4
            pixel[0] = value
            pixel[1] = value
            pixel[2] = value
            pixel[3] = 0xFF
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else {
        FileHandle.standardError.write(Data("append failed: \(String(describing: writer.error))\n".utf8))
        exit(1)
    }
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
guard writer.status == .completed else {
    FileHandle.standardError.write(Data("finish failed: \(String(describing: writer.error))\n".utf8))
    exit(1)
}
