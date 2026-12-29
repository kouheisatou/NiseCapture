import AppKit
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let output = root.appendingPathComponent("sync-test.mp4")
var didRecord = false
var closed = false
var received = 0
let camera = Camera(receive)
func receive(_ event: CaptureEvent) {
    switch event {
    case .frame(let frame):
        received += 1
        precondition(frame.eyes && frame.lower && frame.hz == 32728 && frame.mode == .bothParallel)
    case .writing(let active): if active { didRecord = true }
    case .saving: print("saving")
    case .saved(let path):
        print(path.lastPathComponent, "display", received, "end", closed)
        precondition(didRecord && path == output && closed)
        camera.stop { exit(0) }
    case .failed(let s):
        print("ERROR", s)
        exit(4)
    case .waiting(_): break
    case .closed(_): closed = true
    }
}
camera.select(.bothParallel)
camera.start(usb: URL(fileURLWithPath: CommandLine.arguments[2]), secret: "test-stream", stereo: true)
camera.record(to: output)
DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
    print("timeout")
    exit(2)
}
dispatchMain()
