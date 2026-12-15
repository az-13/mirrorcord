import AppKit

/// A card in Mirrorcord's dark style, over the window's content, that offers one thing: an icon in a coloured circle,
/// a title, a sentence, a few short points, and two buttons. Used for the Wi-Fi offers (pausing the AirDrop radio,
/// turning on Wi-Fi mirroring for a phone).
///
/// Not a sheet: the picture stays live behind it, and nothing (quitting included) waits for an answer.
@MainActor
final class OfferSheet: NSView {
    struct Point { let symbol: String; let text: String }

    private var completion: ((Bool) -> Void)?
    private let card = NSView()

    /// True while an offer is showing on `window`.
    static func isShowing(on window: NSWindow) -> Bool {
        window.contentView?.subviews.contains { $0 is OfferSheet } ?? false
    }

    /// Shows the card over `window`'s content. `completion(true)` when the main button is clicked; not called if the
    /// window closes first.
    static func show(on window: NSWindow, symbol: String, tint: NSColor, title: String, message: String,
                     points: [Point], primary: String, secondary: String = "Not Now",
                     completion: @escaping (Bool) -> Void) {
        guard let content = window.contentView, !isShowing(on: window) else { return }
        let offer = OfferSheet(symbol: symbol, tint: tint, title: title, message: message, points: points,
                               primary: primary, secondary: secondary)
        offer.completion = completion
        offer.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(offer)
        NSLayoutConstraint.activate([
            offer.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            offer.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            offer.topAnchor.constraint(equalTo: content.topAnchor),
            offer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        offer.alphaValue = 0
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; offer.animator().alphaValue = 1 }
    }

    private init(symbol: String, tint: NSColor, title: String, message: String, points: [Point], primary: String,
                 secondary: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0, alpha: 0.55).cgColor   // dims the picture behind
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.97).cgColor
        card.layer?.cornerRadius = 16
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.08).cgColor
        card.shadow = NSShadow()
        card.layer?.shadowOpacity = 0.5
        card.layer?.shadowRadius = 18
        card.layer?.shadowOffset = CGSize(width: 0, height: -4)
        card.appearance = NSAppearance(named: .darkAqua)

        // The icon: a white symbol on a soft gradient disc.
        let badge = NSView()
        badge.wantsLayer = true
        let disc = CAGradientLayer()
        disc.colors = [tint.blended(withFraction: 0.25, of: .white)!.cgColor, tint.cgColor]
        disc.startPoint = CGPoint(x: 0.5, y: 1)
        disc.endPoint = CGPoint(x: 0.5, y: 0)
        disc.cornerRadius = 30
        disc.frame = CGRect(x: 0, y: 0, width: 60, height: 60)
        badge.layer?.addSublayer(disc)
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 26, weight: .semibold)
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(icon)
        badge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 60), badge.heightAnchor.constraint(equalToConstant: 60),
            icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor), icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
        ])

        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 17, weight: .semibold)
        heading.textColor = .white
        heading.alignment = .center

        let body = NSTextField(wrappingLabelWithString: message)
        body.font = .systemFont(ofSize: 13)
        body.textColor = NSColor(calibratedWhite: 0.78, alpha: 1)
        body.alignment = .center
        body.preferredMaxLayoutWidth = 270

        // The points, in a soft rounded box.
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 9
        for point in points {
            let symbolView = NSImageView(image: NSImage(systemSymbolName: point.symbol, accessibilityDescription: nil) ?? NSImage())
            symbolView.symbolConfiguration = .init(pointSize: 13, weight: .medium)
            symbolView.contentTintColor = tint.blended(withFraction: 0.35, of: .white)
            symbolView.widthAnchor.constraint(equalToConstant: 20).isActive = true
            let text = NSTextField(wrappingLabelWithString: point.text)
            text.font = .systemFont(ofSize: 12)
            text.textColor = NSColor(calibratedWhite: 0.88, alpha: 1)
            // A fixed width (the box's, less its padding and the symbol), so the height is measured at the width
            // the text gets.
            text.preferredMaxLayoutWidth = 214
            text.widthAnchor.constraint(equalToConstant: 214).isActive = true
            text.setContentCompressionResistancePriority(.required, for: .vertical)
            let row = NSStackView(views: [symbolView, text])
            row.orientation = .horizontal
            row.alignment = .firstBaseline
            row.spacing = 8
            list.addArrangedSubview(row)
        }
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(calibratedWhite: 1, alpha: 0.06).cgColor
        box.layer?.cornerRadius = 10
        list.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(list)
        box.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 14),
            list.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -14),
            list.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            list.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
            box.widthAnchor.constraint(equalToConstant: 270),
        ])

        let no = NSButton(title: secondary, target: nil, action: #selector(decline))
        no.bezelStyle = .rounded
        no.keyEquivalent = "\u{1b}"
        let yes = NSButton(title: primary, target: nil, action: #selector(accept))
        yes.bezelStyle = .rounded
        yes.keyEquivalent = "\r"   // the default button: drawn in the accent colour
        no.target = self; yes.target = self
        let buttons = NSStackView(views: [no, yes])
        buttons.orientation = .horizontal
        buttons.spacing = 10

        let stack = NSStackView(views: [badge, heading, body] + (points.isEmpty ? [] : [box]) + [buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.setCustomSpacing(16, after: badge)
        stack.setCustomSpacing(18, after: points.isEmpty ? body : box)
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 20, bottom: 20, right: 20)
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
            card.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    // The card takes the clicks and scrolls over the picture, so nothing reaches the phone while it shows.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) ?? self }
    override func mouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    @objc private func accept() { end(true) }
    @objc private func decline() { end(false) }

    private func end(_ yes: Bool) {
        let done = completion
        completion = nil
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; animator().alphaValue = 0 }) { [weak self] in
            self?.removeFromSuperview()
        }
        done?(yes)
    }
}
