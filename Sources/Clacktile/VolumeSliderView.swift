// A volume slider that lives inside an NSMenuItem.
//
// The slider is continuous so the level changes live while dragging
// (`onChange`), and reports the release separately (`onCommit`) so the app
// can play one preview keystroke at the final level instead of a burst of
// clicks during the drag.

import AppKit

final class VolumeSliderView: NSView {
    /// Called for every movement, including the final one.
    var onChange: ((Float) -> Void)?
    /// Called once when the user lets go of the mouse.
    var onCommit: ((Float) -> Void)?

    private let slider: NSSlider
    private let lowIcon: NSImageView
    private let highIcon: NSImageView

    /// Horizontal inset matching standard menu-item text (the state column).
    private static let leadingInset: CGFloat = 20
    private static let trailingInset: CGFloat = 14
    private static let iconSize: CGFloat = 16
    private static let gap: CGFloat = 6

    var value: Float {
        get { Float(slider.doubleValue) }
        set { slider.doubleValue = Double(min(max(newValue, 0), 1)) }
    }

    init(width: CGFloat = 260) {
        slider = NSSlider(value: 0.7, minValue: 0, maxValue: 1, target: nil, action: nil)
        lowIcon = NSImageView()
        highIcon = NSImageView()
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 30))

        slider.isContinuous = true
        slider.controlSize = .small
        slider.setAccessibilityLabel("Volume")
        slider.target = self
        slider.action = #selector(sliderMoved(_:))

        lowIcon.image = Self.symbol("speaker.fill")
        highIcon.image = Self.symbol("speaker.wave.3.fill")
        for icon in [lowIcon, highIcon] {
            icon.imageScaling = .scaleProportionallyDown
            icon.contentTintColor = .secondaryLabelColor
        }

        addSubview(lowIcon)
        addSubview(slider)
        addSubview(highIcon)
        layoutControls()
        autoresizingMask = [.width]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        layoutControls()
    }

    // Frame-based layout: menu-item views are sized by the menu, and plain
    // frames avoid Auto Layout passes every time the menu opens.
    private func layoutControls() {
        let h = bounds.height
        let s = Self.iconSize
        let iconY = (h - s) / 2
        lowIcon.frame = NSRect(x: Self.leadingInset, y: iconY, width: s, height: s)
        let highX = bounds.width - Self.trailingInset - s
        highIcon.frame = NSRect(x: highX, y: iconY, width: s, height: s)
        let sliderX = lowIcon.frame.maxX + Self.gap
        let sliderWidth = max(40, highX - Self.gap - sliderX)
        let sliderHeight = slider.intrinsicContentSize.height
        slider.frame = NSRect(x: sliderX, y: (h - sliderHeight) / 2, width: sliderWidth, height: sliderHeight)
    }

    @objc private func sliderMoved(_ sender: NSSlider) {
        let v = value
        onChange?(v)
        // NSSlider has no "ended" callback. During its tracking loop AppKit
        // updates NSApp.currentEvent with every event it pulls, so the action
        // fired by the release carries a left-mouse-up. (Works inside menu
        // tracking too, which is the only place this view is used.)
        if NSApp.currentEvent?.type == .leftMouseUp {
            onCommit?(v)
        }
    }

    private static func symbol(_ name: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        return image?.withSymbolConfiguration(config)
    }
}
