// Reports when new content reaches the screen, using ScreenCaptureKit frame display times.
//
//   frame-observer window <CGWindowID>   frames of one window (content changes only)
//   frame-observer center <w_pt> <h_pt>  a centered region of the main display
//
// Prints "READY" once capture runs, then one line per new frame:
//   FRAME <displayTime seconds, CACurrentMediaTime base> <pixels> <bg> <fg> <hash>
// bg/fg count pixels matching the zdit background and text colors.
// Runs until stdin closes. Needs the Screen Recording permission.
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

setvbuf(stdout, nil, _IOLBF, 0)
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func seconds(_ t: UInt64) -> Double {
    Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1e9
}

final class Output: NSObject, SCStreamOutput, SCStreamDelegate {
    var ready = false
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
            let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
            let info = atts.first,
            let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
            let display = info[.displayTime] as? UInt64,
            let pb = CMSampleBufferGetImageBuffer(sb)
        else { return }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        var bg = 0
        var fg = 0
        var hash: UInt64 = 1_469_598_103_934_665_603
        for y in Swift.stride(from: 0, to: h, by: 2) {
            let row = base + y * bpr
            for x in Swift.stride(from: 0, to: w, by: 2) {
                let p = row + x * 4
                let b = Int(p[0]), g = Int(p[1]), r = Int(p[2])
                if abs(r - 30) <= 3 && abs(g - 31) <= 3 && abs(b - 34) <= 3 {
                    bg += 1
                } else if r >= 190 && g >= 190 && b >= 190 {
                    fg += 1
                }
                hash = (hash ^ UInt64(r | g << 8 | b << 16)) &* 1_099_511_628_211
            }
        }
        if !ready {
            ready = true
            print("READY")
        }
        print(String(format: "FRAME %.6f %d %d %d %016llx", seconds(display), (w / 2) * (h / 2), bg, fg, hash))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("ERROR \(error)")
        exit(1)
    }
}

let args = CommandLine.arguments
guard args.count >= 3 else {
    print("usage: frame-observer window <id> | center <w_pt> <h_pt>")
    exit(2)
}
let output = Output()
var stream: SCStream?
// Initialize the CoreGraphics connection on the main thread before the async work.
let mainID = CGMainDisplayID()

Task {
    do {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let config = SCStreamConfiguration()
        config.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        config.queueDepth = 8
        config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let filter: SCContentFilter
        if args[1] == "window" {
            guard let id = UInt32(args[2]), let win = content.windows.first(where: { $0.windowID == id }) else {
                print("ERROR window not found")
                exit(1)
            }
            filter = SCContentFilter(desktopIndependentWindow: win)
            config.width = Int(win.frame.width * 2)
            config.height = Int(win.frame.height * 2)
        } else {
            guard let display = content.displays.first(where: { $0.displayID == mainID }), args.count >= 4,
                let w = Double(args[2]), let h = Double(args[3])
            else {
                print("ERROR main display not found")
                exit(1)
            }
            filter = SCContentFilter(display: display, excludingWindows: [])
            let dw = Double(display.width), dh = Double(display.height)
            config.sourceRect = CGRect(x: (dw - w) / 2, y: (dh - h) / 2, width: w, height: h)
            config.width = Int(w * 2)
            config.height = Int(h * 2)
        }
        let s = SCStream(filter: filter, configuration: config, delegate: output)
        try s.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "frames"))
        try await s.startCapture()
        stream = s
    } catch {
        print("ERROR \(error)")
        exit(1)
    }
}

// Stop when the parent closes stdin.
DispatchQueue.global().async {
    while readLine() != nil {}
    exit(0)
}
dispatchMain()
