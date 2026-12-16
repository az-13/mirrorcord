import AppKit

/// The welcome window: cable or Wi-Fi, connecting the iPhone that way, then the control engine. Shown on first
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
    private var page = 0
    private var pages: [NSView] = []
    private let pageHost = NSView()
    private let backButton = NSButton(title: "Back", target: nil, action: nil)
    private let nextButton = NSButton(title: "Continue", target: nil, action: nil)
    private let statusDot = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private var statusTimer: Timer?
    private var nativeRadio: NSButton!
    private var pythonRadio: NSButton!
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
        show(page: 0)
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

        pages = [heroPage(), choicePage(), connectPage(), enginePage()]
    }

    /// The first-run hero, in iPhone Mirroring's style: app icon, a big heading, and three plain bullets — honest
    /// about what Mirrorcord does (no Continuity or notifications; it works without a T2 chip).
    private func heroPage() -> NSView {
        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 88).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 88).isActive = true

        let heading = NSTextField(labelWithString: "Welcome to Mirrorcord")
        heading.font = .systemFont(ofSize: 28, weight: .bold)
        heading.alignment = .center

        let sub = NSTextField(labelWithString: "See your iPhone and use it right here — no Continuity, no T2 chip needed.")
        sub.font = .systemFont(ofSize: 13)
        sub.textColor = .secondaryLabelColor
        sub.alignment = .center

        let bullets = NSStackView(views: [
            bulletRow("iphone", "See its screen", "Your iPhone, live in a window on your Mac."),
            bulletRow("hand.point.up.left", "Click, swipe, type", "Control it with your mouse, trackpad, and keyboard."),
            bulletRow("wifi", "Cable or Wi-Fi", "Connect over USB, or wirelessly on the same network."),
        ])
        bullets.orientation = .vertical
        bullets.alignment = .leading
        bullets.spacing = 14
        bullets.widthAnchor.constraint(equalToConstant: 400).isActive = true

        let stack = NSStackView(views: [icon, heading, sub, bullets])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(20, after: sub)
        return stack
    }

    private func bulletRow(_ symbol: String, _ titleText: String, _ subtitleText: String) -> NSView {
        let image = NSImageView()
        image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        image.symbolConfiguration = .init(pointSize: 22, weight: .regular)
        image.contentTintColor = .controlAccentColor
        image.translatesAutoresizingMaskIntoConstraints = false
        image.widthAnchor.constraint(equalToConstant: 40).isActive = true

        let heading = NSTextField(labelWithString: titleText)
        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        let subtitle = NSTextField(labelWithString: subtitleText)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        let text = NSStackView(views: [heading, subtitle])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1

        let row = NSStackView(views: [image, text])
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
            body("See and control your iPhone from this Mac. Click to tap, drag or swipe with two fingers to scroll, "
                 + "and type to type."),
            ask,
            tiles[0],
            tiles[1],
            body("Mirrorcord asks again each time it opens, so you can switch whenever you like.", secondary: true),
        ], gaps: [8, 20, 8, 8, 12])
    }

    private func choose(_ choice: Connection) {
        connection = choice
        tiles.forEach { $0.isSelected = $0.connection == choice }
        pages[1] = connectPage()
    }

    private func connectPage() -> NSView {
        statusDot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        statusDot.symbolConfiguration = .init(pointSize: 7, weight: .regular)
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let status = NSStackView(views: [statusDot, statusLabel])
        status.spacing = 6
        status.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth).isActive = true

        if connection == .cable {
            let steps = stack([
                step(1, "Connect your iPhone to this Mac with a USB cable."),
                step(2, "Unlock the iPhone. If it asks whether to trust this computer, tap Trust."),
                step(3, "When macOS asks to use the camera and microphone, click OK. A connected iPhone's screen counts "
                     + "as a camera and its sound as a microphone. Nothing is recorded."),
            ])
            return column([
                title("Connect with the cable"),
                body("Mirrorcord shows the iPhone as soon as it's plugged in."),
                steps,
                status,
            ], gaps: [8, 18, 18])
        }
        let steps = stack([
            step(1, "Plug your iPhone into this Mac with a USB cable, just this once."),
            step(2, "Unlock the iPhone. If it asks whether to trust this computer, tap Trust."),
            step(3, "In the Mirrorcord window, click Turn On Wi-Fi if it asks. Then unplug the cable."),
        ])
        return column([
            title("Set up Wi-Fi"),
            body("The cable is needed once, so this Mac and the iPhone can meet. After that, the iPhone shows up "
                 + "whenever it's on the same Wi-Fi network as this Mac."),
            steps,
            status,
        ], gaps: [8, 18, 18])
    }

    private func stack(_ rows: [NSView]) -> NSStackView {
        let list = NSStackView(views: rows)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 10
        return list
    }

    private func enginePage() -> NSView {
        nativeRadio = NSButton(radioButtonWithTitle: "Native (recommended)", target: self, action: #selector(pickEngine(_:)))
        pythonRadio = NSButton(radioButtonWithTitle: "Python", target: self, action: #selector(pickEngine(_:)))
        nativeRadio.state = engine == .native ? .on : .off
        pythonRadio.state = engine == .python ? .on : .off

        return column([
            title("Choose how to control the iPhone"),
            body("Mirrorcord can send your clicks and typing to the iPhone in two ways. You can change this later in "
                 + "Device > Control Engine."),
            nativeRadio,
            detail("Built into Mirrorcord. Ready in under half a second, with nothing to install."),
            pythonRadio,
            detail("Uses the open-source pymobiledevice3. Takes a few seconds to start, and downloads about 200 MB "
                   + "the first time."),
            body("Either way, Developer Mode needs to be on in the iPhone's Settings, under Privacy & Security. If it "
                 + "isn't, Mirrorcord shows you how.", secondary: true),
        ], gaps: [8, 18, 3, 12, 3, 20])
    }

    // MARK: Navigation

    private func show(page newPage: Int) {
        page = newPage
        pageHost.subviews.forEach { $0.removeFromSuperview() }
        let view = pages[newPage]
        view.translatesAutoresizingMaskIntoConstraints = false
        pageHost.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: pageHost.topAnchor),
            view.leadingAnchor.constraint(equalTo: pageHost.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: pageHost.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: pageHost.bottomAnchor),
        ])
        backButton.isHidden = newPage == 0
        nextButton.title = newPage == pages.count - 1 ? "Get Started" : "Continue"
        statusTimer?.invalidate()
        statusTimer = nil
        if newPage == 1 {
            onConnectPage?(connection)
            tick()
            statusTimer = Timer.scheduledTimer(timeInterval: 0.5, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        }
    }

    @objc private func goNext() {
        if page < pages.count - 1 { show(page: page + 1) } else { window?.close() }
    }

    @objc private func goBack() {
        if page > 0 { show(page: page - 1) }
    }

    @objc private func pickEngine(_ sender: NSButton) {
        engine = sender === pythonRadio ? .python : .native
    }

    @objc private func tick() {
        let (text, color) = phoneStatus?() ?? ("Waiting for your iPhone…", .systemOrange)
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

    /// The explanation under a radio button, lined up with its title.
    private func detail(_ text: String) -> NSView {
        let label = wrapping(text, width: textWidth - 20)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        let indent = NSStackView(views: [label])
        indent.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        return indent
    }

    private func step(_ number: Int, _ text: String) -> NSView {
        let digit = NSTextField(labelWithString: "\(number).")
        digit.textColor = .secondaryLabelColor
        digit.alignment = .right
        digit.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let row = NSStackView(views: [digit, wrapping(text, width: textWidth - 22)])
        row.alignment = .firstBaseline
        row.spacing = 6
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
