/*
 *  PROJECT ToooT (ToooT_UI)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 */

import AppKit

/// D-90: maps each open document window to the `AudioHost.instanceID` of the
/// session it hosts, so surfaces with no SwiftUI window handle (the app menu,
/// the app-scope palette defaults) can address the working window's document
/// instead of broadcasting `object: nil` to every open one.
///
/// Registration is done by `WindowInstanceRegistrar` (TrackerUI.swift), a
/// background `NSViewRepresentable` planted in `TrackerAppView`'s root: its
/// NSView sees the document window in `viewDidMoveToWindow` and hands it to
/// `register(_:instanceID:)`. The registry itself watches
/// `willCloseNotification` so a closed window's entry is dropped.
@MainActor
public final class WindowDocumentRegistry {
    public static let shared = WindowDocumentRegistry()

    /// Window identity → hosted session's instanceID.
    private var instances: [ObjectIdentifier: UUID] = [:]
    /// Per-window willClose observers, keyed like `instances`.
    private var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    private init() {}

    /// Records that `window` hosts the session with `instanceID`.
    /// Re-registering the same window replaces its mapping (SwiftUI can
    /// rebuild the registrar view without closing the window).
    public func register(_ window: NSWindow, instanceID: UUID) {
        let key = ObjectIdentifier(window)
        instances[key] = instanceID
        guard closeObservers[key] == nil else { return }
        closeObservers[key] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.removeEntry(key)
            }
        }
    }

    /// Drops `window`'s mapping (also called from its willClose observer).
    public func remove(_ window: NSWindow) {
        removeEntry(ObjectIdentifier(window))
    }

    private func removeEntry(_ key: ObjectIdentifier) {
        instances[key] = nil
        if let token = closeObservers.removeValue(forKey: key) {
            NotificationCenter.default.removeObserver(token)
        }
    }

    /// The instance hosted by `window`, if it is a registered document window.
    public func instanceID(for window: NSWindow?) -> UUID? {
        guard let window else { return nil }
        return instances[ObjectIdentifier(window)]
    }

    /// The instance hosted by the window the user is working in. Sheets keep
    /// key status on their own (palette) window, so the sheet's parent is
    /// tried too; the main window is the last fallback. Returns nil when no
    /// registered document window is in play — callers then post
    /// `object: nil`, the legacy broadcast.
    public func keyWindowInstanceID() -> UUID? {
        let app = NSApplication.shared
        if let id = instanceID(for: app.keyWindow) { return id }
        if let id = instanceID(for: app.keyWindow?.sheetParent) { return id }
        return instanceID(for: app.mainWindow)
    }
}
