import Foundation

/// Stub for the headless build: this binary has no SwiftUI window.
enum TVMirrorApp {
    static func main() {
        FileHandle.standardError.write(Data("This build has no GUI. Use --headless or --discover.\n".utf8))
        exit(2)
    }
}
