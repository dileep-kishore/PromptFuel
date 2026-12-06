#!/usr/bin/env swift
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

struct CaptureError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func panelWindow(of pid: Int32) -> CGWindowID? {
    let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    for window in windows {
        guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
              let bounds = window[kCGWindowBounds as String] as? [String: NSNumber],
              (bounds["Width"]?.intValue ?? 0) >= 320, (bounds["Height"]?.intValue ?? 0) >= 320
        else { continue }
        return (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value
    }
    return nil
}

func capture(executable: URL, theme: String, account: String?, destination: URL) throws {
    let fixture = UUID().uuidString
    let child = Process()
    child.executableURL = executable
    var options = ["--ui-testing", fixture, "--show-overview", "--appearance", theme]
    if let account { options += ["--fixture-account", account] }
    child.arguments = options
    try child.run()
    defer {
        if child.isRunning { child.terminate(); child.waitUntilExit() }
        UserDefaults.standard.removePersistentDomain(forName: "io.github.dileep-kishore.PromptFuel.ui-testing." + fixture)
    }
    var window: CGWindowID?
    for _ in 0..<80 {
        guard child.isRunning else { break }
        if let id = panelWindow(of: child.processIdentifier) { window = id; break }
        Thread.sleep(forTimeInterval: 0.1)
    }
    guard let window else { throw CaptureError(message: "The fixture window did not open.") }
    Thread.sleep(forTimeInterval: 0.4)
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(fixture + ".png")
    defer { try? FileManager.default.removeItem(at: temporary) }
    let screen = Process()
    screen.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    screen.arguments = ["-x", "-o", "-l", String(window), temporary.path]
    try screen.run()
    screen.waitUntilExit()
    guard screen.terminationStatus == 0,
          let source = CGImageSourceCreateWithURL(temporary as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw CaptureError(message: "Could not capture the fixture window. Check screen recording access.") }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard let pixels = context.makeImage() else { throw CaptureError(message: "Could not read the fixture pixels.") }
    CGImageDestinationAddImage(output, pixels, nil)
    guard CGImageDestinationFinalize(output) else { throw CaptureError(message: "Could not write the PNG.") }
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let executable = root.appendingPathComponent("dist/PromptFuel.app/Contents/MacOS/PromptFuel")
let docs = root.appendingPathComponent("docs/images", isDirectory: true)
try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
try capture(executable: executable, theme: "light", account: nil, destination: docs.appendingPathComponent("overview-light.png"))
try capture(executable: executable, theme: "dark", account: nil, destination: docs.appendingPathComponent("overview-dark.png"))
try capture(executable: executable, theme: "light", account: "antigravityWork", destination: docs.appendingPathComponent("account-detail.png"))
