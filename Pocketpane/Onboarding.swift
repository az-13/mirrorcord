import AppKit

/// The welcome screen: what Pocketpane does, connecting the iPhone, choosing the control engine, and the basics.
/// Shown once on first launch, and again from Help > Welcome to Pocketpane…
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    static let currentVersion = 1
    static var isNeeded: Bool { UserDefaults.standard.integer(forKey: "onboardingVersion") < currentVersion }

    static let teal = NSColor(srgbRed: 0x1D / 255, green: 0xB8 / 255, blue: 0xC8 / 255, alpha: 1)
    static let indigo = NSColor(srgbRed: 0x4B / 255, green: 0x55 / 255, blue: 0xD6 / 255, alpha: 1)

    /// The user reached the Connect page: a good moment to start the picture (macOS asks for Camera access then).
    var onConnectPage: (() -> Void)?
    /// The window closed, finished or early, with the engine picked on the Control page.
    var onFinish: ((RemoteControl.Engine) -> Void)?
    /// The live connection line on the Connect page: text and dot colour.
    var phoneStatus: (() -> (String, NSColor))?

    private var engine = RemoteControl.Engine.current
    private var page = 0
    private var pages: [NSView] = []
    private let pageHost = NSView()
    private let dots = NSStackView()
    private let backButton = NSButton(title: "Back", target: nil, action: nil)
    private let nextButton = NSButton(title: "Continue", target: nil, action: nil)
    private var statusTimer: Timer?
    private let statusDot = NSView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var cards: [EngineCard] = []
    private var finished = false

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 600),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "Welcome to Pocketpane"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1)
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build()
        show(page: 0, animated: false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Layout

    private func build() {
        guard let window else { return }
        let backdrop = BackdropView()
        window.contentView = backdrop

        pageHost.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(pageHost)

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(footer)
        let hairline = NSBox()
        hairline.boxType = .custom
        hairline.borderWidth = 0
        hairline.fillColor = NSColor(calibratedWhite: 1, alpha: 0.08)
        hairline.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(hairline)

        dots.orientation = .horizontal
        dots.spacing = 6
        dots.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(dots)

        for (button, action) in [(backButton, #selector(goBack)), (nextButton, #selector(goNext))] {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.font = .systemFont(ofSize: 13, weight: button === nextButton ? .semibold : .regular)
        }
        nextButton.keyEquivalent = "\r"
        nextButton.bezelColor = Self.teal
        let buttons = NSStackView(views: [backButton, nextButton])
        buttons.spacing = 10
        buttons.translatesAutoresizingMaskIntoConstraints = false
        footer.addSubview(buttons)

        NSLayoutConstraint.activate([
            pageHost.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 46),
            pageHost.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 40),
            pageHost.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -40),
            pageHost.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 68),
            hairline.topAnchor.constraint(equalTo: footer.topAnchor),
            hairline.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            hairline.heightAnchor.constraint(equalToConstant: 1),
            dots.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 28),
            dots.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            buttons.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -24),
            buttons.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])

        pages = [welcomePage(), connectPage(), enginePage(), donePage()]
    }

    private func welcomePage() -> NSView {
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.shadow = {
            let s = NSShadow()
            s.shadowColor = Self.teal.withAlphaComponent(0.45)
            s.shadowBlurRadius = 28
            s.shadowOffset = NSSize(width: 0, height: -6)
            return s
        }()
        size(icon, 112, 112)
        let title = label("Welcome to Pocketpane", size: 30, weight: .bold)
        let subtitle = label("Your iPhone, live in a window on your Mac.", size: 15, color: .white.withAlphaComponent(0.68))
        let features = NSStackView(views: [
            featureRow("iphone", "Live screen over USB",
                       "Up to 60 frames a second, on your Mac's screen about 12 ms after it arrives."),
            featureRow("hand.tap", "Full control",
                       "Click to tap, drag to swipe, type to type. Home, volume and lock buttons too."),
            featureRow("speaker.wave.2", "Sound on your Mac",
                       "Hear the iPhone through your Mac, with a one-click mute."),
        ])
        features.orientation = .vertical
        features.alignment = .leading
        features.spacing = 16
        return column([icon, title, subtitle, features], spacing: 10, after: [icon: 20, subtitle: 30])
    }

    private func connectPage() -> NSView {
        let steps = NSStackView(views: [
            stepRow(1, "Plug it in with a USB cable",
                    "Pocketpane works over the cable, which keeps the picture fast and sharp."),
            stepRow(2, "Unlock it and tap Trust",
                    "If the iPhone asks whether to trust this Mac, tap Trust and enter your passcode on the phone."),
            stepRow(3, "Click OK for Camera and Microphone",
                    "macOS treats the iPhone's screen like a camera and its sound like a microphone. "
                    + "Nothing is recorded or sent anywhere."),
        ])
        steps.orientation = .vertical
        steps.alignment = .leading
        steps.spacing = 18

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4
        size(statusDot, 8, 8)
        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = .white.withAlphaComponent(0.85)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
        let pill = NSStackView(views: [statusDot, statusLabel])
        pill.spacing = 8
        pill.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 8, right: 16)
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 15
        pill.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.06).cgColor
        pill.layer?.borderWidth = 1
        pill.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor

        let head = header("cable.connector", "Connect your iPhone", "Three quick steps, only the first time.")
        return column([head, steps, pill], spacing: 0, after: [head: 30, steps: 30])
    }

    private func enginePage() -> NSView {
        let native = EngineCard(engine: .native, symbol: "bolt.fill", title: "Native", badge: "Recommended", lines: [
            ("cpu", "Built into Pocketpane"),
            ("hare", "Ready in about 0.2 s"),
            ("checkmark.seal", "Nothing to install"),
        ])
        let python = EngineCard(engine: .python, symbol: "shippingbox", title: "Python", badge: nil, lines: [
            ("terminal", "Uses pymobiledevice3"),
            ("tortoise", "Ready in about 1.5 s"),
            ("arrow.down.circle", "One-time 200 MB setup"),
        ])
        cards = [native, python]
        for card in cards {
            card.onSelect = { [weak self] engine in self?.select(engine) }
        }
        select(engine)
        let row = NSStackView(views: cards)
        row.spacing = 16

        let note = NSStackView(views: [symbol("wrench.and.screwdriver", 13, .white.withAlphaComponent(0.55)),
                                       label("Both need Developer Mode on the iPhone (Settings > Privacy & Security > "
                                             + "Developer Mode). If it's off, Pocketpane shows you how to turn it on.",
                                             size: 12, color: .white.withAlphaComponent(0.6), align: .left, width: 430)])
        note.alignment = .top
        note.spacing = 10

        let head = header("slider.horizontal.3", "Choose a control engine",
                          "This sends your clicks and keys to the iPhone.\nYou can change it any time in Device > Control Engine.")
        return column([head, row, note], spacing: 0, after: [head: 26, row: 22])
    }

    private func donePage() -> NSView {
        let shortcuts: [(String, String)] = [
            ("Click", "Tap"), ("Drag", "Swipe"),
            ("Right-click", "Long press"), ("Two fingers", "Swipe on the trackpad"),
            ("⌘V", "Paste to the iPhone"), ("⇧⌘H", "Home"),
            ("⌘K", "Control on or off"), ("⌘S", "Screenshot to Desktop"),
        ]
        var rows: [[NSView]] = []
        for i in stride(from: 0, to: shortcuts.count, by: 2) {
            rows.append([shortcut(shortcuts[i]), shortcut(shortcuts[i + 1])])
        }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 14
        grid.columnSpacing = 36
        let head = header("checkmark", "You're all set",
                          "Keep the iPhone unlocked while you use it. A few things worth knowing:")
        let footnote = label("This screen is in Help > Welcome to Pocketpane… if you need it again.",
                             size: 11, color: .white.withAlphaComponent(0.42))
        return column([head, grid, footnote], spacing: 0, after: [head: 30, grid: 30])
    }

    // MARK: Navigation

    private func show(page newPage: Int, animated: Bool) {
        let old = pageHost.subviews.last
        let new = pages[newPage]
        page = newPage
        if old !== new {
            pageHost.subviews.filter { $0 !== old }.forEach { $0.removeFromSuperview() }
            new.translatesAutoresizingMaskIntoConstraints = false
            pageHost.addSubview(new)
            let centered = new.centerYAnchor.constraint(equalTo: pageHost.centerYAnchor, constant: -6)
            centered.priority = .defaultHigh
            NSLayoutConstraint.activate([
                centered,
                new.topAnchor.constraint(greaterThanOrEqualTo: pageHost.topAnchor),
                new.centerXAnchor.constraint(equalTo: pageHost.centerXAnchor),
                new.widthAnchor.constraint(lessThanOrEqualTo: pageHost.widthAnchor),
            ])
            if animated, let old {
                new.alphaValue = 0
                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = 0.2
                    new.animator().alphaValue = 1
                    old.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    guard let self, self.pages[self.page] !== old else { return }   // came back to it meanwhile
                    old.removeFromSuperview()
                    old.alphaValue = 1
                })
            } else {
                old?.removeFromSuperview()
            }
        }
        backButton.isHidden = page == 0
        nextButton.title = page == pages.count - 1 ? "Start Using Pocketpane" : "Continue"
        refreshDots()
        statusTimer?.invalidate()
        statusTimer = nil
        if page == 1 {
            onConnectPage?()
            tick()
            statusTimer = Timer.scheduledTimer(timeInterval: 0.5, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        }
    }

    @objc private func goNext() {
        if page < pages.count - 1 { show(page: page + 1, animated: true) } else { window?.close() }
    }

    @objc private func goBack() {
        if page > 0 { show(page: page - 1, animated: true) }
    }

    @objc private func tick() {
        let (text, color) = phoneStatus?() ?? ("Waiting for your iPhone…", .systemOrange)
        statusLabel.stringValue = text
        statusDot.layer?.backgroundColor = color.cgColor
    }

    private func select(_ engine: RemoteControl.Engine) {
        self.engine = engine
        for card in cards { card.isSelected = card.engine == engine }
    }

    private func refreshDots() {
        dots.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for i in pages.indices {
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3.5
            dot.layer?.backgroundColor = (i == page ? Self.teal : NSColor(calibratedWhite: 1, alpha: 0.22)).cgColor
            size(dot, i == page ? 20 : 7, 7)
            dots.addArrangedSubview(dot)
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard !finished else { return }
        finished = true
        statusTimer?.invalidate()
        statusTimer = nil
        UserDefaults.standard.set(Self.currentVersion, forKey: "onboardingVersion")
        onFinish?(engine)
    }

    // MARK: Building blocks

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .white,
                       align: NSTextAlignment = .center, width: CGFloat? = nil) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: text)
        l.font = .systemFont(ofSize: size, weight: weight)
        l.textColor = color
        l.alignment = align
        l.isSelectable = false
        if let width {
            l.preferredMaxLayoutWidth = width
            l.widthAnchor.constraint(equalToConstant: width).isActive = true
        }
        return l
    }

    private func symbol(_ name: String, _ points: CGFloat, _ color: NSColor, weight: NSFont.Weight = .regular) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = .init(pointSize: points, weight: weight)
        view.contentTintColor = color
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    private func size(_ view: NSView, _ width: CGFloat, _ height: CGFloat) {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
        view.heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    private func column(_ views: [NSView], spacing: CGFloat, after: [NSView: CGFloat] = [:]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = spacing
        for (view, gap) in after { stack.setCustomSpacing(gap, after: view) }
        return stack
    }

    /// A glowing icon tile, a title and a line of explanation.
    private func header(_ symbolName: String, _ title: String, _ subtitle: String) -> NSView {
        let tile = GradientTile(symbol: symbolName, size: 56, points: 24)
        let t = label(title, size: 24, weight: .bold)
        let s = label(subtitle, size: 13, color: .white.withAlphaComponent(0.62), width: 470)
        return column([tile, t, s], spacing: 8, after: [tile: 16])
    }

    private func featureRow(_ symbolName: String, _ title: String, _ detail: String) -> NSView {
        let tile = NSView()
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 10
        tile.layer?.backgroundColor = Self.teal.withAlphaComponent(0.15).cgColor
        size(tile, 38, 38)
        let icon = symbol(symbolName, 17, Self.teal, weight: .medium)
        icon.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(icon)
        icon.centerXAnchor.constraint(equalTo: tile.centerXAnchor).isActive = true
        icon.centerYAnchor.constraint(equalTo: tile.centerYAnchor).isActive = true
        return textRow(leading: tile, title, detail)
    }

    private func stepRow(_ number: Int, _ title: String, _ detail: String) -> NSView {
        let badge = NSTextField(labelWithString: "\(number)")
        badge.font = .systemFont(ofSize: 13, weight: .bold)
        badge.textColor = .white
        badge.alignment = .center
        let circle = GradientTile(symbol: nil, size: 28, points: 0)
        circle.layer?.cornerRadius = 14
        badge.translatesAutoresizingMaskIntoConstraints = false
        circle.addSubview(badge)
        badge.centerXAnchor.constraint(equalTo: circle.centerXAnchor).isActive = true
        badge.centerYAnchor.constraint(equalTo: circle.centerYAnchor).isActive = true
        return textRow(leading: circle, title, detail)
    }

    private func textRow(leading: NSView, _ title: String, _ detail: String) -> NSView {
        let text = NSStackView(views: [label(title, size: 13, weight: .semibold, align: .left, width: 400),
                                       label(detail, size: 12, color: .white.withAlphaComponent(0.6), align: .left, width: 400)])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        let row = NSStackView(views: [leading, text])
        row.alignment = .top
        row.spacing = 14
        return row
    }

    private func shortcut(_ item: (String, String)) -> NSView {
        let cap = NSTextField(labelWithString: item.0)
        cap.font = .systemFont(ofSize: 12, weight: .semibold)
        cap.textColor = .white
        cap.alignment = .center
        cap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let box = NSStackView(views: [cap])
        box.distribution = .fill
        box.edgeInsets = NSEdgeInsets(top: 0, left: 9, bottom: 0, right: 9)
        box.heightAnchor.constraint(equalToConstant: 24).isActive = true
        box.wantsLayer = true
        box.layer?.cornerRadius = 6
        box.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.16).cgColor
        box.widthAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true
        let text = label(item.1, size: 12, color: .white.withAlphaComponent(0.78), align: .left)
        let row = NSStackView(views: [box, text])
        row.spacing = 12
        return row
    }
}

/// The window's background: near-black with a soft teal glow at the top and a hint of indigo at the bottom.
private final class BackdropView: NSView {
    private let top = CAGradientLayer()
    private let bottom = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1).cgColor
        for (glow, color, alpha, center, edge) in [
            (top, OnboardingWindowController.teal, 0.30, CGPoint(x: 0.5, y: 1.05), CGPoint(x: 1.15, y: 0.45)),
            (bottom, OnboardingWindowController.indigo, 0.16, CGPoint(x: 0.1, y: -0.1), CGPoint(x: 0.75, y: 0.4)),
        ] {
            glow.type = .radial
            glow.colors = [color.withAlphaComponent(alpha).cgColor, color.withAlphaComponent(0).cgColor]
            glow.startPoint = center
            glow.endPoint = edge
            layer?.addSublayer(glow)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        top.frame = bounds
        bottom.frame = bounds
        CATransaction.commit()
    }
}

/// A rounded square (or circle) filled with the teal-to-indigo gradient, with an optional white symbol.
private final class GradientTile: NSView {
    init(symbol: String?, size: CGFloat, points: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        if let gradient = layer as? CAGradientLayer {
            gradient.colors = [OnboardingWindowController.teal.cgColor, OnboardingWindowController.indigo.cgColor]
            gradient.startPoint = CGPoint(x: 0, y: 1)
            gradient.endPoint = CGPoint(x: 1, y: 0)
        }
        layer?.cornerRadius = size * 0.26
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size).isActive = true
        heightAnchor.constraint(equalToConstant: size).isActive = true
        if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let icon = NSImageView(image: image)
            icon.symbolConfiguration = .init(pointSize: points, weight: .semibold)
            icon.contentTintColor = .white
            icon.translatesAutoresizingMaskIntoConstraints = false
            addSubview(icon)
            icon.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
            icon.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func makeBackingLayer() -> CALayer { CAGradientLayer() }
}

/// One choice on the Control page. Click anywhere on it to pick it.
private final class EngineCard: NSView {
    let engine: RemoteControl.Engine
    var onSelect: ((RemoteControl.Engine) -> Void)?
    var isSelected = false { didSet { updateLook() } }
    private let title: String
    private let check = NSImageView()

    init(engine: RemoteControl.Engine, symbol: String, title: String, badge: String?, lines: [(String, String)]) {
        self.engine = engine
        self.title = title
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.borderWidth = 1.5
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 236).isActive = true

        let tile = GradientTile(symbol: symbol, size: 34, points: 15)
        check.translatesAutoresizingMaskIntoConstraints = false
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let top = NSStackView(views: [tile, spacer, check])
        top.alignment = .top

        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 17, weight: .semibold)
        name.textColor = .white
        var titleViews: [NSView] = [name]
        if let badge {
            let tag = NSTextField(labelWithString: badge.uppercased())
            tag.font = .systemFont(ofSize: 9.5, weight: .bold)
            tag.textColor = OnboardingWindowController.teal
            let pill = NSStackView(views: [tag])
            pill.edgeInsets = NSEdgeInsets(top: 2.5, left: 7, bottom: 2.5, right: 7)
            pill.wantsLayer = true
            pill.layer?.cornerRadius = 8
            pill.layer?.backgroundColor = OnboardingWindowController.teal.withAlphaComponent(0.16).cgColor
            titleViews.append(pill)
        }
        let titleRow = NSStackView(views: titleViews)
        titleRow.spacing = 8

        var rows: [NSView] = [top, titleRow]
        for (symbolName, text) in lines {
            let icon = NSImageView(image: NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) ?? NSImage())
            icon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
            icon.contentTintColor = NSColor(calibratedWhite: 1, alpha: 0.5)
            icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
            let line = NSTextField(labelWithString: text)
            line.font = .systemFont(ofSize: 12)
            line.textColor = NSColor(calibratedWhite: 1, alpha: 0.75)
            let row = NSStackView(views: [icon, line])
            row.spacing = 7
            rows.append(row)
        }
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 9
        stack.setCustomSpacing(14, after: top)
        stack.setCustomSpacing(12, after: titleRow)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -18),
            top.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        updateLook()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func updateLook() {
        let teal = OnboardingWindowController.teal
        layer?.backgroundColor = (isSelected ? teal.withAlphaComponent(0.10) : NSColor(calibratedWhite: 1, alpha: 0.04)).cgColor
        layer?.borderColor = (isSelected ? teal : NSColor(calibratedWhite: 1, alpha: 0.12)).cgColor
        check.image = NSImage(systemSymbolName: isSelected ? "checkmark.circle.fill" : "circle", accessibilityDescription: nil)
        check.symbolConfiguration = .init(pointSize: 18, weight: .medium)
        check.contentTintColor = isSelected ? teal : NSColor(calibratedWhite: 1, alpha: 0.25)
        setAccessibilityValue(isSelected ? 1 : 0)
    }

    override func mouseDown(with event: NSEvent) { onSelect?(engine) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilityLabel() -> String? { "\(title) engine" }
    override func accessibilityPerformPress() -> Bool { onSelect?(engine); return true }
}
