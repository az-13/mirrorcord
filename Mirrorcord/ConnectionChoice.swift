import AppKit

/// How Mirrorcord reaches the iPhone. Picked on the welcome screen, and again each time Mirrorcord opens (the last
/// answer is the suggestion).
/// - cable: the USB cable only.
/// - wifi: Wi-Fi only, even with the cable plugged in (it may just be charging). The cable is needed once, so this
///   Mac and the iPhone can meet.
enum Connection: String {
    case cable, wifi

    /// The last choice; nil before the first.
    static var last: Connection? {
        get { UserDefaults.standard.string(forKey: "connection").flatMap(Connection.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: "connection") }
    }

    var other: Connection { self == .cable ? .wifi : .cable }
    var symbol: String { self == .cable ? "cable.connector" : "wifi" }
    var title: String { self == .cable ? "Cable" : "Wi-Fi" }
    var detail: String {
        switch self {
        case .cable: return "Plug the iPhone into this Mac. The sharpest picture and the quickest touch."
        case .wifi: return "No cable. The iPhone and this Mac on the same Wi-Fi network."
        }
    }
    var tint: NSColor { self == .cable ? .systemIndigo : .systemBlue }
}

/// One big clickable choice: an icon, a name and a line of explanation. The selected one has an accent ring and a tick.
@MainActor
final class ChoiceTile: NSView {
    let connection: Connection
    var onClick: (() -> Void)?
    var isSelected = false { didSet { updateLook() } }

    private let dark: Bool
    private let check = NSImageView()
    private var hovering = false { didSet { updateLook() } }
    private var pressed = false { didSet { updateLook() } }

    /// `dark`: drawn for Mirrorcord's dark window; otherwise in the system's own light or dark look.
    init(_ connection: Connection, dark: Bool, width: CGFloat) {
        self.connection = connection
        self.dark = dark
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12
        if dark { appearance = NSAppearance(named: .darkAqua) }

        let badge = NSView()
        badge.wantsLayer = true
        let disc = CAGradientLayer()
        disc.colors = [connection.tint.blended(withFraction: 0.25, of: .white)!.cgColor, connection.tint.cgColor]
        disc.startPoint = CGPoint(x: 0.5, y: 1)
        disc.endPoint = CGPoint(x: 0.5, y: 0)
        disc.cornerRadius = 18
        disc.frame = CGRect(x: 0, y: 0, width: 36, height: 36)
        badge.layer?.addSublayer(disc)
        let icon = NSImageView(image: NSImage(systemSymbolName: connection.symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 16, weight: .semibold)
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(icon)
        badge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 36), badge.heightAnchor.constraint(equalToConstant: 36),
            icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor), icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
        ])

        let name = NSTextField(labelWithString: connection.title)
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        name.textColor = dark ? .white : .labelColor
        let line = NSTextField(wrappingLabelWithString: connection.detail)
        line.font = .systemFont(ofSize: 11.5)
        line.textColor = dark ? NSColor(calibratedWhite: 0.72, alpha: 1) : .secondaryLabelColor
        // A fixed width (the tile's, less padding, icon and tick), so the height is measured at the width it gets.
        let textWidth = width - 14 - 36 - 10 - 10 - 18 - 12
        line.preferredMaxLayoutWidth = textWidth
        line.setContentCompressionResistancePriority(.required, for: .vertical)

        check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        check.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        check.contentTintColor = .controlAccentColor

        // Plain constraints rather than stacks: the tile grows with the text, whatever its length.
        for view in [name, line, check] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        addSubview(badge)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            name.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            line.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            line.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            line.widthAnchor.constraint(equalToConstant: textWidth),
            line.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11),
            check.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            check.centerYAnchor.constraint(equalTo: centerYAnchor),
            check.widthAnchor.constraint(equalToConstant: 18),
            heightAnchor.constraint(greaterThanOrEqualTo: badge.heightAnchor, constant: 22),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(connection.title). \(connection.detail)")
        updateLook()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // The whole tile is one button.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) != nil ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseDragged(with event: NSEvent) { pressed = bounds.contains(convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        if inside { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateLook() }

    private func updateLook() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = NSColor.controlAccentColor
            var fill: NSColor
            if isSelected {
                fill = accent.withAlphaComponent(dark ? 0.20 : 0.10)
            } else if dark {
                fill = NSColor(calibratedWhite: 1, alpha: hovering ? 0.11 : 0.06)
            } else {
                fill = hovering ? .unemphasizedSelectedContentBackgroundColor : .controlBackgroundColor
            }
            if pressed { fill = accent.withAlphaComponent(0.30) }
            layer?.backgroundColor = fill.cgColor
            layer?.borderWidth = isSelected ? 2 : 1
            layer?.borderColor = (isSelected ? accent : dark ? NSColor(calibratedWhite: 1, alpha: 0.12) : .separatorColor).cgColor
        }
        check.alphaValue = isSelected ? 1 : 0
    }
}

/// The card Mirrorcord opens with: Cable or Wi-Fi? It sits over the window's content, and nothing connects until one
/// is picked. Return takes the suggested one (the last choice); the arrow keys and Tab move between them.
@MainActor
final class ConnectionChooser: NSView {
    private var completion: ((Connection?) -> Void)?
    private var tiles: [ChoiceTile] = []
    private let hint = NSTextField(labelWithString: "")
    private let card = NSView()
    private let cancellable: Bool
    private var highlighted: Connection { didSet { refresh() } }

    static func isShowing(on window: NSWindow) -> Bool {
        window.contentView?.subviews.contains { $0 is ConnectionChooser } ?? false
    }

    /// Takes the card away without an answer (the choice was made somewhere else).
    static func remove(from window: NSWindow) {
        window.contentView?.subviews.filter { $0 is ConnectionChooser }.forEach { ($0 as? ConnectionChooser)?.finish(nil, answer: false) }
    }

    /// `completion(choice)`, or `completion(nil)` when cancelled (Esc or Cancel; only offered when `cancellable`).
    static func show(on window: NSWindow, suggested: Connection, cancellable: Bool,
                     completion: @escaping (Connection?) -> Void) {
        guard let content = window.contentView, !isShowing(on: window) else { return }
        let chooser = ConnectionChooser(suggested: suggested, cancellable: cancellable)
        chooser.completion = completion
        chooser.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(chooser)
        NSLayoutConstraint.activate([
            chooser.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            chooser.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            chooser.topAnchor.constraint(equalTo: content.topAnchor),
            chooser.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.makeFirstResponder(chooser)   // keys come here, not to the phone
        chooser.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; chooser.animator().alphaValue = 1 }
    }

    private init(suggested: Connection, cancellable: Bool) {
        highlighted = suggested
        self.cancellable = cancellable
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0, alpha: 0.55).cgColor   // dims what's behind
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 1).cgColor
        card.layer?.cornerRadius = 16
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor
        card.shadow = NSShadow()
        card.layer?.shadowOpacity = 0.5
        card.layer?.shadowRadius = 18
        card.layer?.shadowOffset = CGSize(width: 0, height: -4)
        card.appearance = NSAppearance(named: .darkAqua)

        let heading = NSTextField(labelWithString: "How do you want to connect?")
        heading.font = .systemFont(ofSize: 17, weight: .semibold)
        heading.textColor = .white
        heading.alignment = .center

        let sub = NSTextField(labelWithString: cancellable ? "Pick one. You can switch back the same way."
                                                           : "Mirrorcord asks each time it opens.")
        sub.font = .systemFont(ofSize: 12)
        sub.textColor = NSColor(calibratedWhite: 0.7, alpha: 1)
        sub.alignment = .center

        tiles = [Connection.cable, .wifi].map { choice in
            let tile = ChoiceTile(choice, dark: true, width: 272)
            tile.onClick = { [weak self] in self?.finish(choice, answer: true) }
            return tile
        }

        hint.font = .systemFont(ofSize: 11)
        hint.textColor = NSColor(calibratedWhite: 0.55, alpha: 1)
        hint.alignment = .center

        var views: [NSView] = [heading, sub]
        views += tiles
        views.append(hint)
        if cancellable {
            let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
            cancel.bezelStyle = .rounded
            views.append(cancel)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(4, after: heading)
        stack.setCustomSpacing(16, after: sub)
        stack.setCustomSpacing(12, after: tiles[1])
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 16, bottom: 18, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            stack.topAnchor.constraint(equalTo: card.topAnchor),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            card.centerXAnchor.constraint(equalTo: centerXAnchor),
            card.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func refresh() {
        tiles.forEach { $0.isSelected = $0.connection == highlighted }
        hint.stringValue = "Press Return for \(highlighted.title)"
    }

    // Clicks and scrolls stop here, so nothing reaches the phone while the card is up.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) ?? self }
    override func mouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: finish(highlighted, answer: true)             // Return, Enter
        case 48, 123, 124, 125, 126: highlighted = highlighted.other   // Tab, arrows
        case 53 where cancellable: finish(nil, answer: true)        // Esc
        default: break                                              // swallowed: not for the phone
        }
    }

    @objc private func cancelPressed() { finish(nil, answer: true) }

    /// `answer: false` takes the card away without calling back.
    fileprivate func finish(_ choice: Connection?, answer: Bool) {
        guard let done = completion else { return }
        completion = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; animator().alphaValue = 0 }) { [weak self] in
            self?.removeFromSuperview()
        }
        if answer { done(choice) }
    }
}
