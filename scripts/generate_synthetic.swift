import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: 320, AVVideoHeightKey: 180,
    AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 80000,
                                      AVVideoMaxKeyFrameIntervalKey: 24]
])
input.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
    sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
                                 kCVPixelBufferWidthKey as String: 320,
                                 kCVPixelBufferHeightKey as String: 180])
writer.shouldOptimizeForNetworkUse = true
writer.add(input)
guard writer.startWriting() else { fatalError("Synthetic writer could not start") }
writer.startSession(atSourceTime: .zero)
let queue = DispatchQueue(label: "synthetic.writer")
let finished = DispatchSemaphore(value: 0)
var frame = 0
var finishing = false
input.requestMediaDataWhenReady(on: queue) {
    while input.isReadyForMoreMediaData && frame < 7200 {
        autoreleasepool {
            var optional: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &optional)
            let buffer = optional!
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: 320, height: 180,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)!
            context.setFillColor(CGColor(red: CGFloat(frame % 256)/255, green: 0.2, blue: 0.4, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: CGFloat(frame % 300), y: 70, width: 20, height: 40))
            // White bars encode elapsed seconds, making seeking visibly distinct.
            for bit in 0..<10 where ((frame / 12) >> bit) & 1 == 1 {
                context.fill(CGRect(x: CGFloat(bit*28), y: 10, width: 15, height: 20))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 12)) else {
                fatalError("Synthetic frame append failed")
            }
            frame += 1
        }
    }
    if frame == 7200 && !finishing {
        finishing = true
        input.markAsFinished()
        writer.finishWriting { finished.signal() }
    }
}
guard finished.wait(timeout: .now()+120) == .success, writer.status == .completed else {
    fatalError("Synthetic generation timeout/failure")
}
print("Generated synthetic600s fixture")

let seconds = CMTimeGetSeconds(AVURLAsset(url: output).duration)
guard seconds >= 599 && seconds <= 601 else { fatalError("Unexpected fixture duration") }
let metadata: [String: Any] = ["duration_seconds": seconds, "frames": frame, "source": "synthetic", "private_data": false]
try JSONSerialization.data(withJSONObject: metadata).write(to: output.deletingLastPathComponent().appendingPathComponent("build/synthetic-metadata.json"))

