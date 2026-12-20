// Compile with TVMirror/Sources/Capture.swift. Geometry must not start capture or use the stream clock.
import Foundation

// Link the unused capture and test-pattern paths without the rest of the engine.
enum AudioEncoder { static var rate: Int { fatalError("unexpected audio access") } }
func now() -> Double { fatalError("unexpected clock access") }
func log(_ message: String) { fatalError("unexpected log: \(message)") }
func tr(_ en: String, _ ru: String) -> String { en }

func check(_ w: Int, _ h: Int, height: Int, canvasWidth: Int, override: Int? = nil) -> CGRect {
    let geometry = ScreenCapture.mirrorGeometry(sourceWidth: w, sourceHeight: h,
                                                targetHeight: height, targetWidth: override)!
    precondition(geometry.width == canvasWidth && geometry.height == height)
    let canvas = CGRect(x: 0, y: 0, width: canvasWidth, height: height)
    let rect = geometry.destinationRect
    precondition(!rect.isEmpty && canvas.contains(rect))
    precondition(rect.midX == canvas.midX && rect.midY == canvas.midY)
    for edge in [rect.minX, rect.minY, rect.maxX, rect.maxY] {
        precondition(edge.truncatingRemainder(dividingBy: 2) == 0, "unaligned NV12 edge: \(rect)")
    }
    // Equal even margins can move each edge by at most one pixel from the ideal fit.
    let aspect = CGFloat(w) / CGFloat(h)
    if aspect < canvas.width / canvas.height {
        precondition(rect.height == canvas.height && abs(rect.width - rect.height * aspect) <= 2)
    } else {
        precondition(rect.width == canvas.width && abs(rect.height - rect.width / aspect) <= 2)
    }
    return rect
}

for (width, height) in [(1920, 1080), (1280, 720)] {
    let full = check(3840, 2160, height: height, canvasWidth: width)
    precondition(full == CGRect(x: 0, y: 0, width: width, height: height))
    let mac = check(1440, 900, height: height, canvasWidth: width)
    precondition(mac.minX == (height == 1080 ? 96 : 64) && mac.minY == 0)
    for (w, h) in [(1470, 956), (2560, 1664)] {
        let notch = check(w, h, height: height, canvasWidth: width)
        precondition(notch.minX > mac.minX && notch.minY == 0)
    }
    let ultra = check(3440, 1440, height: height, canvasWidth: width)
    precondition(ultra.minX == 0 && ultra.minY > 0)
    print("\(width)×\(height): 16:9, 16:10, 1470×956, 2560×1664 and ultrawide fit centered")
}

let custom = check(1920, 1080, height: 1080, canvasWidth: 1440, override: 1440)
precondition(custom.minY > 0 && custom.minX == 0)
for (w, h) in [(0, 0), (0, 956), (1470, 0)] {
    precondition(ScreenCapture.mirrorGeometry(sourceWidth: w, sourceHeight: h, targetHeight: 1080) == nil)
}
precondition(ScreenCapture.mirrorGeometry(sourceWidth: 1470, sourceHeight: 956, targetHeight: 0) == nil)
precondition(ScreenCapture.mirrorGeometry(sourceWidth: 1470, sourceHeight: 956, targetHeight: 720, targetWidth: 0) == nil)
print("Explicit canvas width respected; zero-sized sources and canvases rejected")
