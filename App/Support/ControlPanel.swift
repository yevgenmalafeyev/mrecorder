import AppKit

/// What the detached control panel shows; built by the app delegate from the recording state.
struct ControlPanelState {
    struct Button {
        let symbol: String
        let tooltip: String
        var tint: NSColor? = nil
        var enabled = true
        let action: () -> Void
    }

    var symbol: String
    var tint: NSColor?
    var text: String
    /// Mic muted indicator next to the time.
    var muted = false
    /// Second line, e.g. post-processing progress; hidden when nil.
    var detail: String?
    var buttons: [Button]
}

/// "Detached" mode: a small floating panel that replaces the menu-bar icon. It can be dragged anywhere,
/// to any display, never takes keyboard focus from the app being recorded, and is not recorded itself
/// (captures exclude this app's windows). The app has no Dock icon either way.
final class ControlPanelController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let mutedView = NSImageView()
    private let detailLabel = NSTextField(labelWithString: "")
    private let buttonRow = NSStackView()
    private var actions: [() -> Void] = []
    /// Builds the full menu (the same items as the menu-bar icon) for the "…" button.
    var menuProvider: (() -> NSMenu)?
    var onMoveToTray: (() -> Void)?

    private static let originKey = "controlPanelTopLeft"

    var isVisible: Bool { panel?.isVisible == true }

    func show(state: ControlPanelState, near anchor: NSRect? = nil) {
        let p = panel ?? makePanel()
        panel = p
        update(state)
        place(p, near: anchor)
        p.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    func update(_ state: ControlPanelState) {
        guard let p = panel else { return }
        iconView.image = NSImage(systemSymbolName: state.symbol, accessibilityDescription: nil)
        iconView.contentTintColor = state.tint
        label.stringValue = state.text
        mutedView.isHidden = !state.muted
        detailLabel.stringValue = state.detail ?? ""
        detailLabel.isHidden = state.detail == nil

        // Rebuild the buttons only when they change, so a click in progress is never interrupted by the timer.
        let signature = state.buttons.map { "\($0.symbol)|\($0.enabled)|\($0.tint?.description ?? "")" }
        if signature != currentSignature {
            currentSignature = signature
            buttonRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
            actions = state.buttons.map(\.action)
            for (i, b) in state.buttons.enumerated() {
                buttonRow.addArrangedSubview(makeButton(b.symbol, b.tooltip, tint: b.tint, enabled: b.enabled,
                                                        tag: i, action: #selector(runAction(_:))))
            }
            buttonRow.addArrangedSubview(makeButton("ellipsis.circle", "More", tag: -1, action: #selector(showMenu(_:))))
            buttonRow.addArrangedSubview(makeButton("menubar.arrow.up.rectangle", "Move to Tray", tag: -1,
                                                    action: #selector(moveToTray)))
        } else {
            actions = state.buttons.map(\.action) // closures capture fresh state
        }
        resizeKeepingTopLeft(p)
    }

    private var currentSignature: [String] = []

    // MARK: - Actions

    @objc private func runAction(_ sender: NSButton) {
        guard actions.indices.contains(sender.tag) else { return }
        actions[sender.tag]()
    }

    @objc private func showMenu(_ sender: NSButton) {
        guard let menu = menuProvider?() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func moveToTray() { onMoveToTray?() }

    // MARK: - Panel

    private func makePanel() -> NSPanel {
        let p = ControlPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 70),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.title = "mRecorder"
        p.delegate = self

        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        p.contentView = background

        iconView.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        mutedView.image = NSImage(systemSymbolName: "mic.slash.fill", accessibilityDescription: "Microphone muted")
        mutedView.contentTintColor = .systemOrange
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusRow = NSStackView(views: [iconView, label, mutedView])
        statusRow.spacing = 6
        buttonRow.spacing = 4

        let column = NSStackView(views: [statusRow, buttonRow, detailLabel])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        column.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: background.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: background.trailingAnchor),
            column.topAnchor.constraint(equalTo: background.topAnchor),
            column.bottomAnchor.constraint(equalTo: background.bottomAnchor),
            // Wide enough for "Saving…" and a long timer, so the panel doesn't jump as the text changes.
            column.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
            detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
        ])
        return p
    }

    private func makeButton(_ symbol: String, _ tooltip: String, tint: NSColor? = nil, enabled: Bool = true,
                            tag: Int, action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip) ?? NSImage()
        let b = FirstMouseButton(image: image, target: self, action: action)
        // Drawn without a bezel: bezel styles tint symbols with the accent colour and ignore contentTintColor.
        b.isBordered = false
        b.imageScaling = .scaleNone
        b.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        b.contentTintColor = tint ?? .labelColor
        b.wantsLayer = true
        b.layer?.cornerRadius = 6
        b.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.1).cgColor
        b.toolTip = tooltip
        b.setAccessibilityLabel(tooltip)
        b.isEnabled = enabled
        b.alphaValue = enabled ? 1 : 0.4
        b.tag = tag
        NSLayoutConstraint.activate([
            b.widthAnchor.constraint(equalToConstant: 32),
            b.heightAnchor.constraint(equalToConstant: 26),
        ])
        return b
    }

    private func resizeKeepingTopLeft(_ p: NSPanel) {
        guard let content = p.contentView else { return }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        guard size != p.frame.size else { return }
        let topLeft = NSPoint(x: p.frame.minX, y: p.frame.maxY)
        p.setFrame(NSRect(x: topLeft.x, y: topLeft.y - size.height, width: size.width, height: size.height), display: true)
    }

    /// Where the user left the panel; otherwise under the menu-bar icon (or the top right of the main screen).
    private func place(_ p: NSPanel, near anchor: NSRect?) {
        resizeKeepingTopLeft(p)
        if let s = UserDefaults.standard.string(forKey: Self.originKey) {
            let pt = NSPointFromString(s)
            p.setFrameTopLeftPoint(pt)
        } else if let anchor {
            p.setFrameTopLeftPoint(NSPoint(x: anchor.maxX - p.frame.width, y: anchor.minY - 6))
        } else if let screen = NSScreen.main {
            p.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.maxX - p.frame.width - 20, y: screen.visibleFrame.maxY - 20))
        }
        ensureOnScreen()
    }

    /// After a display is unplugged (or the saved position is on a screen that is gone), bring the panel back.
    func ensureOnScreen() {
        guard let p = panel else { return }
        let visible = NSScreen.screens.contains { $0.visibleFrame.intersection(p.frame).width >= 40 && $0.visibleFrame.intersection(p.frame).height >= 20 }
        guard !visible, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        p.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.maxX - p.frame.width - 20, y: screen.visibleFrame.maxY - 20))
    }

    func windowDidMove(_ notification: Notification) {
        guard let p = panel else { return }
        UserDefaults.standard.set(NSStringFromPoint(NSPoint(x: p.frame.minX, y: p.frame.maxY)), forKey: Self.originKey)
    }
}

/// Never becomes key, so clicking it leaves the keyboard with the app the user is working in.
private final class ControlPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Reacts to the first click even though its window is never key and the app stays inactive.
private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
