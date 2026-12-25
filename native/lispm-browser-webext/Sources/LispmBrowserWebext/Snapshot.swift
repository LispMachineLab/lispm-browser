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
    /// Writes `file` atomically on success, or `file + ".error"` on failure.
    static func capture(address: Int, file: String, x: Double, y: Double, width: Double, height: Double) -> Bool {
        guard let view = findWebView(address: address) else { return false }

        let targetURL = URL(fileURLWithPath: file)
        let partURL = URL(fileURLWithPath: file + ".part")
        let errorURL = URL(fileURLWithPath: file + ".error")
        let fm = FileManager.default
        try? fm.removeItem(at: targetURL)
        try? fm.removeItem(at: partURL)
        try? fm.removeItem(at: errorURL)

        let config = WKSnapshotConfiguration()
        if width > 0 && height > 0 {
            let requested = CGRect(x: x, y: y, width: width, height: height)
            let clipped = requested.intersection(view.bounds)
            guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else {
                writeError("Requested DOM rectangle is outside the visible viewport", to: errorURL)
                return true
            }
            config.rect = clipped
        }

        view.takeSnapshot(with: config) { image, error in
            if let error {
                writeError(error.localizedDescription, to: errorURL)
                return
            }
            guard let image,
                  let tiff = image.tiffRepresentation,
                  let rep = NSBitmapImageRep(data: tiff),
                  let png = rep.representation(using: .png, properties: [:]) else {
                writeError("Failed to encode WKWebView snapshot as PNG", to: errorURL)
                return
            }
            do {
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try png.write(to: partURL, options: .atomic)
                try? fm.removeItem(at: targetURL)
                try fm.moveItem(at: partURL, to: targetURL)
            } catch {
                try? fm.removeItem(at: partURL)
                writeError(error.localizedDescription, to: errorURL)
            }
        }
        return true
    }

    private static func writeError(_ message: String, to url: URL) {
        try? Data(message.utf8).write(to: url, options: .atomic)
    }
}
