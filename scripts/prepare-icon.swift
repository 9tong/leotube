// Draws the icon in its default look as a 1024×1024 PNG on the macOS icon grid,
// for the README, the disk image and builds without Xcode.
// Usage: swift scripts/prepare-icon.swift Resources/AppIcon.icon Resources/AppIcon.png
// Needs Xcode, for Icon Composer's renderer.
import AppKit

func run(_ tool: String, _ arguments: [String]) throws -> String {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { print("\(tool) failed"); exit(1) }
    return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

let args = CommandLine.arguments
guard args.count == 3 else { print("usage: prepare-icon.swift AppIcon.icon output.png"); exit(1) }
let render = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).png")
defer { try? FileManager.default.removeItem(at: render) }
let developer = try run("/usr/bin/xcode-select", ["-p"])
_ = try run(developer + "/../Applications/Icon Composer.app/Contents/Executables/ictool",
            [args[1], "--export-image", "--output-file", render.path, "--platform", "macOS",
             "--rendition", "Default", "--width", "512", "--height", "512", "--scale", "2"])
guard let icon = NSImage(contentsOf: render)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    print("Icon Composer made no image"); exit(1)
}

// The grid: an 824 pt body in a 1024 pt canvas, with a soft drop shadow.
let size: CGFloat = 1024, body: CGFloat = 824
let context = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
context.interpolationQuality = .high
context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.32))
context.draw(icon, in: CGRect(x: (size - body) / 2, y: (size - body) / 2, width: body, height: body))
let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
try png.write(to: URL(fileURLWithPath: args[2]))
print("wrote \(args[2])")
