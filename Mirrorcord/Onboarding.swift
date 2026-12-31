import AppKit

/// A layer-backed view that fills itself with a diagonal (top-leading to bottom-trailing) gradient, clipped to a
/// rounded corner. Used for the welcome card and the little icon chips.
final class GradientView: NSView {
    private let gradient = CAGradientLayer()
    init(colors: [NSColor], corner: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = corner
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        gradient.colors = colors.map { $0.cgColor }
        gradient.startPoint = CGPoint(x: 0, y: 1)
        gradient.endPoint = CGPoint(x: 1, y: 0)
        layer?.addSublayer(gradient)
    }
    required init?(coder: NSCoder) { fatalError("not used") }
    override func layout() { super.layout(); gradient.frame = bounds }
}

extension NSWindow {
    /// Centres the window on the built-in (laptop) display rather than NSScreen.main. When an external display is set
    /// as the main screen but is powered off, the system still places new windows there — out of sight. Falls back to
    /// main, then any screen, then plain center().
    func centerOnBuiltInScreen() {
        let builtIn = NSScreen.screens.first {
            guard let n = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return CGDisplayIsBuiltin(n) != 0
        }
        guard let screen = builtIn ?? NSScreen.main ?? NSScreen.screens.first else { center(); return }
        let vf = screen.visibleFrame
        setFrameOrigin(NSPoint(x: (vf.midX - frame.width / 2).rounded(),
                               y: (vf.midY - frame.height / 2).rounded()))
    }
}

/// A selectable option card for the wizard: a gradient icon chip, a title and a line of detail, with an accent ring
/// and a tick when chosen. The light-window sibling of ConnectionChoice's ChoiceTile, for any pick-one choice.
@MainActor
final class OptionTile: NSView {
    var onClick: (() -> Void)?
    var isSelected = false { didSet { updateLook() } }
    private let check = NSImageView()
    private var hovering = false { didSet { updateLook() } }
    private var pressed = false { didSet { updateLook() } }

    init(symbol: String, tint: NSColor, title: String, detail: String, width: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 12

        let badge = GradientView(colors: [tint.blended(withFraction: 0.22, of: .white) ?? tint, tint], corner: 9)
        badge.translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(icon)

        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 14, weight: .semibold)
        let line = NSTextField(wrappingLabelWithString: detail)
        line.font = .systemFont(ofSize: 11.5)
        line.textColor = .secondaryLabelColor
        let textWidth = width - 14 - 30 - 10 - 10 - 18 - 12
        line.preferredMaxLayoutWidth = textWidth
        line.setContentCompressionResistancePriority(.required, for: .vertical)

        check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        check.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        check.contentTintColor = .controlAccentColor

        for v in [name, line, check] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        addSubview(badge)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            badge.widthAnchor.constraint(equalToConstant: 30), badge.heightAnchor.constraint(equalToConstant: 30),
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor), icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            name.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 11),
            line.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            line.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            line.widthAnchor.constraint(equalToConstant: textWidth),
            line.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -11),
            check.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            check.centerYAnchor.constraint(equalTo: centerYAnchor),
            check.widthAnchor.constraint(equalToConstant: 18),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 52),
        ])
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel("\(title). \(detail)")
        updateLook()
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) != nil ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseDragged(with event: NSEvent) { pressed = bounds.contains(convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil)); pressed = false
        if inside { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas(); trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateLook() }

    private func updateLook() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = NSColor.controlAccentColor
            var fill: NSColor = isSelected ? accent.withAlphaComponent(0.10)
                : (hovering ? .unemphasizedSelectedContentBackgroundColor : .controlBackgroundColor)
            if pressed { fill = accent.withAlphaComponent(0.30) }
            layer?.backgroundColor = fill.cgColor
            layer?.borderWidth = isSelected ? 2 : 1
            layer?.borderColor = (isSelected ? accent : NSColor.separatorColor).cgColor
        }
        check.alphaValue = isSelected ? 1 : 0
    }
}

/// The welcome window: cable or Wi-Fi, connecting the iPhone or iPad that way, then the control engine. Shown on first
/// launch, and again from Help > Welcome to Mirrorcord…
@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    static let currentVersion = 1
    static var isNeeded: Bool { UserDefaults.standard.integer(forKey: "onboardingVersion") < currentVersion }

    /// The window is on the connect step: time to connect the chosen way (on the cable, macOS asks for Camera access
    /// then).
    var onConnectPage: ((Connection) -> Void)?
    /// The window closed, finished or early, with the choices made.
    var onFinish: ((RemoteControl.Engine, Connection) -> Void)?
    /// The connection line under the steps: text and dot colour.
    var phoneStatus: (() -> (String, NSColor))?

    private var engine = RemoteControl.Engine.current
    private var connection = Connection.last ?? .cable
    private var tiles: [ChoiceTile] = []
    /// The pages, in the order they're shown.
    private enum Page: Int, CaseIterable { case hero, choice, connect, engine }
    private var page = Page.hero
    private var pages: [Page: NSView] = [:]
    private let pageHost = NSView()
    private let backButton = NSButton(title: "Back", target: nil, action: nil)
    private let nextButton = NSButton(title: "Continue", target: nil, action: nil)
    private let statusDot = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var statusTimer: Timer?
    private var engineTiles: [OptionTile] = []
    private var finished = false
    /// The text column's width (window 660 minus the picture and margins).
    private let textWidth: CGFloat = 360

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 440),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Welcome to Mirrorcord"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        build()
        show(page: .hero)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Layout

    private func build() {
        guard let content = window?.contentView else { return }

        pageHost.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(pageHost)

        backButton.target = self
        backButton.action = #selector(goBack)
        nextButton.target = self
        nextButton.action = #selector(goNext)
        nextButton.keyEquivalent = "\r"
        for button in [backButton, nextButton] {
            button.bezelStyle = .rounded
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        }
        let buttons = NSStackView(views: [backButton, nextButton])
        buttons.spacing = 12
        buttons.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(buttons)

        // A single centred column, like iPhone Mirroring's onboarding: the hero, then the setup steps.
        NSLayoutConstraint.activate([
            pageHost.topAnchor.constraint(equalTo: content.topAnchor, constant: 30),
            pageHost.bottomAnchor.constraint(lessThanOrEqualTo: buttons.topAnchor, constant: -16),
            pageHost.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            pageHost.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 32),
            pageHost.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -32),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])

        pages = [.hero: heroPage(), .choice: choicePage(), .connect: connectPage(), .engine: enginePage()]
    }

    /// The first-run hero: a branded indigo-to-teal card with the app icon and title, then three colour-chipped rows —
    /// honest about what Mirrorcord does (no Continuity or notifications; it works without a T2 chip).
    private func heroPage() -> NSView {
        let card = GradientView(colors: [NSColor(srgbRed: 0.35, green: 0.40, blue: 0.95, alpha: 1),
                                         NSColor(srgbRed: 0.11, green: 0.70, blue: 0.80, alpha: 1)], corner: 18)
        card.translatesAutoresizingMaskIntoConstraints = false

        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 72).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 72).isActive = true

        let heading = NSTextField(labelWithString: "Welcome to Mirrorcord")
        heading.font = .systemFont(ofSize: 24, weight: .bold)
        heading.textColor = .white
        heading.alignment = .center

        let sub = NSTextField(wrappingLabelWithString: "See your iPhone or iPad and use it right here — no Continuity, no T2 chip needed.")
        sub.font = .systemFont(ofSize: 13)
        sub.textColor = NSColor.white.withAlphaComponent(0.92)
        sub.alignment = .center
        sub.widthAnchor.constraint(lessThanOrEqualToConstant: 392).isActive = true

        let cardStack = NSStackView(views: [icon, heading, sub])
        cardStack.orientation = .vertical
        cardStack.alignment = .centerX
        cardStack.spacing = 7
        cardStack.setCustomSpacing(10, after: icon)
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cardStack)
        NSLayoutConstraint.activate([
            card.widthAnchor.constraint(equalToConstant: 440),
            cardStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 22),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -22),
            cardStack.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            cardStack.leadingAnchor.constraint(greaterThanOrEqualTo: card.leadingAnchor, constant: 24),
            cardStack.trailingAnchor.constraint(lessThanOrEqualTo: card.trailingAnchor, constant: -24),
        ])

        let bullets = NSStackView(views: [
            bulletRow("iphone", .systemBlue, "See its screen", "Your iPhone or iPad, live in a window on your Mac."),
            bulletRow("hand.point.up.left", .systemPink, "Click, swipe, type", "Control it with your mouse, trackpad, and keyboard."),
            bulletRow("wifi", .systemTeal, "Cable or Wi-Fi", "Connect over USB, or wirelessly on the same network."),
        ])
        bullets.orientation = .vertical
        bullets.alignment = .leading
        bullets.spacing = 13
        bullets.widthAnchor.constraint(equalToConstant: 440).isActive = true

        let stack = NSStackView(views: [card, bullets])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 22
        return stack
    }

    /// A rounded colour chip with a white SF Symbol, like an iOS settings icon.
    private func iconChip(_ symbol: String, _ color: NSColor) -> NSView {
        let chip = GradientView(colors: [color.blended(withFraction: 0.18, of: .white) ?? color, color], corner: 9)
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.widthAnchor.constraint(equalToConstant: 30).isActive = true
        chip.heightAnchor.constraint(equalToConstant: 30).isActive = true
        let img = NSImageView()
        img.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        img.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        img.contentTintColor = .white
        img.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(img)
        NSLayoutConstraint.activate([
            img.centerXAnchor.constraint(equalTo: chip.centerXAnchor),
            img.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
        ])
        return chip
    }

    private func bulletRow(_ symbol: String, _ color: NSColor, _ titleText: String, _ subtitleText: String) -> NSView {
        let chip = iconChip(symbol, color)

        let heading = NSTextField(labelWithString: titleText)
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        let subtitle = NSTextField(labelWithString: subtitleText)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        let text = NSStackView(views: [heading, subtitle])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1

        let row = NSStackView(views: [chip, text])
        row.alignment = .centerY
        row.spacing = 12
        return row
    }

    private func choicePage() -> NSView {
        tiles = [Connection.cable, .wifi].map { choice in
            let tile = ChoiceTile(choice, dark: false, width: textWidth)
            tile.isSelected = choice == connection
            tile.onClick = { [weak self] in self?.choose(choice) }
            return tile
        }
        let ask = NSTextField(labelWithString: "How do you want to connect?")
        ask.font = .boldSystemFont(ofSize: 13)
        return column([
            title("Welcome to Mirrorcord"),
            body("Use your iPhone or iPad from this Mac. Click to tap, drag or swipe with two fingers to scroll, and "
                 + "type to type."),
            ask,
            tiles[0],
            tiles[1],
            body("Mirrorcord asks again each time it opens, so you can switch whenever you like.", secondary: true),
        ], gaps: [8, 20, 8, 8, 12])
    }

    private func choose(_ choice: Connection) {
        connection = choice
        tiles.forEach { $0.isSelected = $0.connection == choice }
        pages[.connect] = connectPage()
    }

    private func connectPage() -> NSView {
        statusDot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        statusDot.symbolConfiguration = .init(pointSize: 7, weight: .regular)
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 2
        statusLabel.cell?.truncatesLastVisibleLine = true
        statusLabel.preferredMaxLayoutWidth = textWidth - 16
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let status = NSStackView(views: [statusDot, statusLabel])
        status.alignment = .firstBaseline
        status.spacing = 6
        status.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth).isActive = true

        if connection == .cable {
            let steps = stack([
                step(1, "Connect your iPhone or iPad to this Mac with a USB cable."),
                step(2, "Unlock it. If it asks whether to trust this computer, tap Trust."),
                step(3, "When macOS asks to use the camera and microphone, click OK. The screen you connect "
                     + "counts as a camera, and its sound as a microphone. Nothing is recorded."),
            ])
            return column([
                title("Connect with the cable"),
                body("Your iPhone or iPad shows up as soon as it's plugged in."),
                steps,
                status,
            ], gaps: [8, 18, 18])
        }
        let steps = stack([
            step(1, "Plug your iPhone or iPad into this Mac with a USB cable, just this once."),
            step(2, "Unlock it. If it asks whether to trust this computer, tap Trust."),
            step(3, "In its Settings, open Privacy & Security and turn on Developer Mode, at the bottom. It restarts; "
                 + "unlock it and tap Turn On."),
            step(4, "Keep the cable in and click Continue. If Mirrorcord asks later, click Turn On Wi-Fi, then unplug."),
        ])
        return column([
            title("Set up Wi-Fi"),
            body("Your iPhone or iPad needs iOS or iPadOS 27 or later, and the cable just once, to meet this Mac. After "
                 + "that, it shows up whenever it's on the same Wi-Fi network as this Mac."),
            steps,
            status,
        ], gaps: [8, 18, 18])
    }

    private func stack(_ rows: [NSView]) -> NSStackView {
        let list = NSStackView(views: rows)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 14
        return list
    }

    private func enginePage() -> NSView {
        let native = OptionTile(symbol: "bolt.fill", tint: .systemIndigo, title: "Native (recommended)",
                                detail: "Built into Mirrorcord. Ready in under half a second, with nothing to install.",
                                width: textWidth)
        native.isSelected = engine == .native
        native.onClick = { [weak self] in self?.pickEngine(.native) }
        let python = OptionTile(symbol: "shippingbox.fill", tint: .systemTeal, title: "Python",
                                detail: "Uses the open-source pymobiledevice3. Takes a few seconds to start, and "
                                      + "downloads about 200 MB the first time.", width: textWidth)
        python.isSelected = engine == .python
        python.onClick = { [weak self] in self?.pickEngine(.python) }
        engineTiles = [native, python]

        return column([
            title("Choose a control engine"),
            body("Mirrorcord can send your clicks and typing to the iPhone or iPad in two ways. You can change this later "
                 + "in Device > Control Engine."),
            native,
            python,
            body("Either way, your iPhone or iPad needs iOS or iPadOS 17.4 or later and Developer Mode, a switch in its "
                 + "Settings under Privacy & Security. If it's off, Mirrorcord shows you how.", secondary: true),
        ], gaps: [8, 16, 10, 20])
    }

    // MARK: Navigation

    private func show(page newPage: Page) {
        guard let view = pages[newPage] else { return }
        page = newPage
        pageHost.subviews.forEach { $0.removeFromSuperview() }
        view.translatesAutoresizingMaskIntoConstraints = false
        pageHost.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: pageHost.topAnchor),
            view.leadingAnchor.constraint(equalTo: pageHost.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: pageHost.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: pageHost.bottomAnchor),
        ])
        backButton.isHidden = newPage == .hero
        nextButton.title = newPage == .engine ? "Get Started" : "Continue"
        statusTimer?.invalidate()
        statusTimer = nil
        if newPage == .connect {
            onConnectPage?(connection)
            tick()
            statusTimer = Timer.scheduledTimer(timeInterval: 0.5, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        }
    }

    @objc private func goNext() {
        if let next = Page(rawValue: page.rawValue + 1) { show(page: next) } else { window?.close() }
    }

    @objc private func goBack() {
        if let previous = Page(rawValue: page.rawValue - 1) { show(page: previous) }
    }

    private func pickEngine(_ chosen: RemoteControl.Engine) {
        engine = chosen
        engineTiles.first?.isSelected = chosen == .native
        engineTiles.last?.isSelected = chosen == .python
    }

    @objc private func tick() {
        let (text, color) = phoneStatus?() ?? ("Waiting for your iPhone or iPad…", .systemOrange)
        statusLabel.stringValue = text
        statusDot.contentTintColor = color
    }

    func windowWillClose(_ notification: Notification) {
        guard !finished else { return }
        finished = true
        statusTimer?.invalidate()
        statusTimer = nil
        UserDefaults.standard.set(Self.currentVersion, forKey: "onboardingVersion")
        onFinish?(engine, connection)
    }

    // MARK: Text

    private func wrapping(_ text: String, width: CGFloat) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.preferredMaxLayoutWidth = width
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        return label
    }

    private func title(_ text: String) -> NSTextField {
        let label = wrapping(text, width: textWidth)
        label.font = .boldSystemFont(ofSize: 20)
        return label
    }

    private func body(_ text: String, secondary: Bool = false) -> NSTextField {
        let label = wrapping(text, width: textWidth)
        label.font = .systemFont(ofSize: secondary ? NSFont.smallSystemFontSize : NSFont.systemFontSize)
        label.textColor = secondary ? .secondaryLabelColor : .labelColor
        return label
    }

    /// A small gradient chip holding the step number, matching the welcome screen's icon chips.
    private func numberChip(_ n: Int) -> NSView {
        let chip = GradientView(colors: [NSColor.systemBlue.blended(withFraction: 0.2, of: .white) ?? .systemBlue, .systemBlue], corner: 7)
        chip.translatesAutoresizingMaskIntoConstraints = false
        chip.widthAnchor.constraint(equalToConstant: 24).isActive = true
        chip.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let num = NSTextField(labelWithString: "\(n)")
        num.font = .systemFont(ofSize: 13, weight: .bold)
        num.textColor = .white
        num.translatesAutoresizingMaskIntoConstraints = false
        chip.addSubview(num)
        NSLayoutConstraint.activate([
            num.centerXAnchor.constraint(equalTo: chip.centerXAnchor),
            num.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
        ])
        return chip
    }

    private func step(_ number: Int, _ text: String) -> NSView {
        let row = NSStackView(views: [numberChip(number), wrapping(text, width: textWidth - 34)])
        row.alignment = .top
        row.spacing = 10
        return row
    }

    private func column(_ views: [NSView], gaps: [CGFloat]) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        for (view, gap) in zip(views, gaps) { stack.setCustomSpacing(gap, after: view) }
        return stack
    }
}
