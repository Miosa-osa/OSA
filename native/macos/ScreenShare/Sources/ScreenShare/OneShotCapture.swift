// OneShotCapture.swift — single-shot ScreenCaptureKit capture for computer_use.
//
// Produces a JPEG (q0.80, longest side 1440), a SHA-256 frame stamp over the
// BGRA pixels, and a 128x128 tone map sampled from the same bitmap. Used by
// the OSA macOS computer_use adapter instead of `screencapture` + `sips`.

import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import ScreenCaptureKit

struct OneShotConfig {
    var outputPath = ""
    var displayIndex = 0
    var region: CGRect?
    var longestSide = 1440
    var quality = 0.80
    var purpose = "observe"
    var noImage = false
    var json = true

    static func parse(_ args: [String]) throws -> OneShotConfig {
        var cfg = OneShotConfig()
        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--capture", "--json":
                break
            case "--no-image":
                cfg.noImage = true
            case "--output":
                i += 1
                guard i < args.count else { throw ConfigError.invalidArguments }
                cfg.outputPath = args[i]
            case "--display":
                i += 1
                guard i < args.count, let v = Int(args[i]), (0...63).contains(v) else { throw ConfigError.invalidArguments }
                cfg.displayIndex = v
            case "--region":
                i += 1
                guard i < args.count else { throw ConfigError.invalidArguments }
                let parts = args[i].split(separator: ",").compactMap { Double($0) }
                guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { throw ConfigError.invalidArguments }
                cfg.region = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
            case "--longest":
                i += 1
                guard i < args.count, let v = Int(args[i]), (64...4096).contains(v) else { throw ConfigError.invalidArguments }
                cfg.longestSide = v
            case "--quality":
                i += 1
                guard i < args.count, let v = Double(args[i]), v > 0, v <= 1 else { throw ConfigError.invalidArguments }
                cfg.quality = v
            case "--purpose":
                i += 1
                guard i < args.count, ["observe", "verify", "tone"].contains(args[i]) else { throw ConfigError.invalidArguments }
                cfg.purpose = args[i]
            default:
                throw ConfigError.invalidArguments
            }
            i += 1
        }
        return cfg
    }
}

enum OneShotCapture {
    static func emit(_ object: [String: Any], exitCode: Int32 = 0) -> Never {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
        exit(exitCode)
    }

    static func run(_ cfg: OneShotConfig) -> Never {
        let startMs = OneShotClock.uptimeMs()
        guard CGPreflightScreenCaptureAccess() else {
            emit(["ok": false, "error": "screen-permission"], exitCode: 77)
        }
        guard #available(macOS 14.0, *) else {
            emit(["ok": false, "error": "macos-14-required"], exitCode: 1)
        }

        var content: SCShareableContent?
        var shareDone = false
        let lock = NSLock()
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { result, error in
            lock.lock()
            if error == nil { content = result }
            shareDone = true
            lock.unlock()
        }
        pump(lock: lock, done: { shareDone }, timeout: 4.0)
        guard let share = content, share.displays.indices.contains(cfg.displayIndex) else {
            emit(["ok": false, "error": "display-unavailable"], exitCode: 1)
        }
        let display = share.displays[cfg.displayIndex]
        let logical = CGDisplayBounds(display.displayID)
        let logicalW = logical.width > 0 ? logical.width : CGFloat(display.width)
        let logicalH = logical.height > 0 ? logical.height : CGFloat(display.height)
        let scaleFactor = logicalW > 0 ? CGFloat(display.width) / logicalW : 1.0

        let capScale = min(1.0, Double(cfg.longestSide) / Double(max(logicalW, logicalH)))
        let config = SCStreamConfiguration()
        config.width = max(1, Int((logicalW * capScale).rounded()))
        config.height = max(1, Int((logicalH * capScale).rounded()))
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsDisplay = true
        if #available(macOS 14.2, *) {
            config.includeChildWindows = false
        }
        config.pixelFormat = kCVPixelFormatType_32BGRA
        let filter = SCContentFilter(display: display, excludingWindows: [])

        var captured: CGImage?
        var captureDone = false
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, error in
            lock.lock()
            if error == nil, let image = image { captured = image }
            captureDone = true
            lock.unlock()
        }
        pump(lock: lock, done: { captureDone }, timeout: 4.0)
        guard let fullImage = captured else {
            emit(["ok": false, "error": "capture-failed"], exitCode: 1)
        }

        // Crop the requested logical region (global logical coordinates).
        var outputImage = fullImage
        var outLogicalX = logical.origin.x
        var outLogicalY = logical.origin.y
        var outLogicalW = logicalW
        var outLogicalH = logicalH
        if let region = cfg.region {
            let imgScaleX = CGFloat(fullImage.width) / max(logicalW, 1)
            let imgScaleY = CGFloat(fullImage.height) / max(logicalH, 1)
            let px = (region.origin.x - logical.origin.x) * imgScaleX
            let py = (region.origin.y - logical.origin.y) * imgScaleY
            let pw = region.width * imgScaleX
            let ph = region.height * imgScaleY
            let cropRect = CGRect(x: px, y: py, width: pw, height: ph)
                .intersection(CGRect(x: 0, y: 0, width: fullImage.width, height: fullImage.height))
            if cropRect.width < 1 || cropRect.height < 1 {
                emit(["ok": false, "error": "region-outside-display"], exitCode: 1)
            }
            if let cropped = fullImage.cropping(to: cropRect) {
                // Cap the cropped image to the longest side (no upscaling).
                let longest = max(cropped.width, cropped.height)
                if longest > cfg.longestSide {
                    let s = CGFloat(cfg.longestSide) / CGFloat(longest)
                    let tw = max(1, Int((CGFloat(cropped.width) * s).rounded()))
                    let th = max(1, Int((CGFloat(cropped.height) * s).rounded()))
                    outputImage = resize(cropped, width: tw, height: th) ?? cropped
                } else {
                    outputImage = cropped
                }
            }
            outLogicalX = region.origin.x
            outLogicalY = region.origin.y
            outLogicalW = region.width
            outLogicalH = region.height
        }

        // Single pass: BGRA bitmap -> SHA-256 stamp + 128x128 tone map.
        let width = outputImage.width
        let height = outputImage.height
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let base = ctx.data else {
            emit(["ok": false, "error": "bitmap-alloc-failed"], exitCode: 1)
        }
        ctx.draw(outputImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixelData = Data(bytes: base, count: width * height * 4)
        let digest = SHA256.hash(data: pixelData)
        let stamp = digest.map { String(format: "%02x", $0) }.joined()

        let toneSize = 128
        var tone = Data(count: toneSize * toneSize * 4)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        tone.withUnsafeMutableBytes { dst in
            guard let out = dst.bindMemory(to: UInt8.self).baseAddress else { return }
            for ty in 0..<toneSize {
                let sy = min(height - 1, (ty * height) / toneSize + height / (toneSize * 2))
                for tx in 0..<toneSize {
                    let sx = min(width - 1, (tx * width) / toneSize + width / (toneSize * 2))
                    let src = (sy * width + sx) * 4
                    let di = (ty * toneSize + tx) * 4
                    out[di] = bytes[src]
                    out[di + 1] = bytes[src + 1]
                    out[di + 2] = bytes[src + 2]
                    out[di + 3] = bytes[src + 3]
                }
            }
        }

        var payload: [String: Any] = [
            "ok": true,
            "media_type": "image/jpeg",
            "image_width": width,
            "image_height": height,
            "logical_x": Double(outLogicalX),
            "logical_y": Double(outLogicalY),
            "logical_width": Double(outLogicalW),
            "logical_height": Double(outLogicalH),
            "scale_factor": Double(scaleFactor),
            "stamp": stamp,
            "tone_width": toneSize,
            "tone_height": toneSize,
            "tone": tone.base64EncodedString(),
            "display_index": cfg.displayIndex,
            "display_id": Int(display.displayID),
            "elapsed_ms": ((OneShotClock.uptimeMs() - startMs) * 100.0).rounded() / 100.0
        ]

        if !cfg.noImage {
            let jpegData = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(jpegData, "public.jpeg" as CFString, 1, nil) else {
                emit(["ok": false, "error": "encode-failed"], exitCode: 1)
            }
            let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: cfg.quality]
            CGImageDestinationAddImage(dest, outputImage, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                emit(["ok": false, "error": "encode-failed"], exitCode: 1)
            }
            let data = jpegData as Data
            if !cfg.outputPath.isEmpty {
                do {
                    try data.write(to: URL(fileURLWithPath: cfg.outputPath))
                } catch {
                    emit(["ok": false, "error": "write-failed"], exitCode: 1)
                }
                payload["path"] = cfg.outputPath
            } else {
                payload["data"] = data.base64EncodedString()
            }
            payload["bytes"] = data.count
        }
        emit(payload)
    }

    private static func resize(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    private static func pump(lock: NSLock, done: () -> Bool, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let finished = done()
            lock.unlock()
            if finished { break }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }
}

enum OneShotClock {
    static func uptimeMs() -> Double {
        return Foundation.ProcessInfo.processInfo.systemUptime * 1000.0
    }
}
