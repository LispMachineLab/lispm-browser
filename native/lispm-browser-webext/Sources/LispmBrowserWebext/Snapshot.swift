// Capturing PNG screenshots of Emacs's WKWebView pages and DOM rectangles.
//
// Copyright (C) 2026  Ryan.K
// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import Foundation
import WebKit

@MainActor
enum Snapshot {
    /// Locate the live WKWebView at `address`, checking the extension host's
    /// tracked tabs first and falling back to walking Emacs's NSWindow hierarchy
    /// so screenshots work even when extensions are disabled.
    static func findWebView(address: Int) -> WKWebView? {
        if let view = Host.shared?.tabs.tab(address: address)?.view {
            return view
        }
        for window in NSApp.windows {
            if let content = window.contentView,
               let found = findWebView(in: content, address: address) {
                return found
            }
        }
        return nil
    }

    private static func findWebView(in root: NSView, address: Int) -> WKWebView? {
        if let webView = root as? WKWebView {
            let ptr = Int(bitPattern: Unmanaged.passUnretained(webView).toOpaque())
            if ptr == address { return webView }
        }
        for child in root.subviews {
            if let found = findWebView(in: child, address: address) {
                return found
            }
        }
        return nil
    }

    /// Start an asynchronous PNG snapshot of the WKWebView at `address`.
    /// When `width > 0` and `height > 0`, crops to `(x, y, width, height)` in
    /// view coordinates; otherwise captures the full visible viewport.
    ///
    /// Existing files at `file` are preserved until PNG encoding succeeds and
    /// then replaced atomically.  Directory destinations are rejected without
    /// modifying them.  Completion status ("OK" or "ERROR: ...") is written
    /// atomically to `statusFile`.
    static func capture(address: Int, file: String, statusFile: String,
                        x: Double, y: Double, width: Double, height: Double) -> Bool {
        guard let view = findWebView(address: address) else { return false }

        let targetURL = URL(fileURLWithPath: file)
        let statusURL = URL(fileURLWithPath: statusFile)
        let fm = FileManager.default

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: targetURL.path, isDirectory: &isDir), isDir.boolValue {
            writeStatus("ERROR: Destination path is a directory: \(file)", to: statusURL)
            return true
        }

        let config = WKSnapshotConfiguration()
        if width > 0 && height > 0 {
            let requested = CGRect(x: x, y: y, width: width, height: height)
            let clipped = requested.intersection(view.bounds)
            guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else {
                writeStatus("ERROR: Requested DOM rectangle is outside the visible viewport", to: statusURL)
                return true
            }
            config.rect = clipped
        }

        view.takeSnapshot(with: config) { image, error in
            if let error {
                writeStatus("ERROR: \(error.localizedDescription)", to: statusURL)
                return
            }
            guard let image,
                  let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                writeStatus("ERROR: Failed to encode WKWebView snapshot as PNG", to: statusURL)
                return
            }
            let parentDir = targetURL.deletingLastPathComponent()
            let tmpURL = parentDir.appendingPathComponent(".lispm-shot-\(UUID().uuidString).png.tmp")
            do {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                var destIsDir: ObjCBool = false
                if fm.fileExists(atPath: targetURL.path, isDirectory: &destIsDir), destIsDir.boolValue {
                    writeStatus("ERROR: Destination path is a directory: \(file)", to: statusURL)
                    return
                }
                try png.write(to: tmpURL, options: .atomic)
                if fm.fileExists(atPath: targetURL.path) {
                    _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
                } else {
                    try fm.moveItem(at: tmpURL, to: targetURL)
                }
                writeStatus("OK", to: statusURL)
            } catch {
                try? fm.removeItem(at: tmpURL)
                writeStatus("ERROR: \(error.localizedDescription)", to: statusURL)
            }
        }
        return true
    }

    private static func writeStatus(_ message: String, to url: URL) {
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".lispm-status-\(UUID().uuidString).tmp")
        do {
            try Data(message.utf8).write(to: tmp, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
            } else {
                try FileManager.default.moveItem(at: tmp, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }
}
