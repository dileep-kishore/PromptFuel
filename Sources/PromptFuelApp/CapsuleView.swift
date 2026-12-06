import AppKit
import QuartzCore

@MainActor
final class CapsuleView: NSView {
    private var layout = StripLayout(readings: [], budget: 160)
    private var indicators: [CALayer] = []
    private var animationCleanup: DispatchWorkItem?
    private var symbols: [String: CGImage] = [:]
    private var renderedReadings: [PinReading]?
    private var renderedBudget: CGFloat?
    private(set) var accessibilitySummary = "Open PromptFuel"

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        for (brand, image) in ProviderMarks.images {
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48, bitsPerSample: 8,
                                          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                          bytesPerRow: 0, bitsPerPixel: 0)
            guard let bitmap, let context = NSGraphicsContext(bitmapImageRep: bitmap) else { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            let rect = CGRect(x: 0, y: 0, width: 48, height: 48)
            image.draw(in: rect)
            NSGraphicsContext.restoreGraphicsState()
            symbols[brand] = bitmap.cgImage
        }
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var intrinsicContentSize: NSSize { NSSize(width: layout.width, height: 22) }

    func update(readings: [PinReading], budget: CGFloat, animated: Bool) {
        guard renderedReadings != readings || renderedBudget != budget else {
            if animated { animate() }
            return
        }
        renderedReadings = readings
        renderedBudget = budget
        layout = StripLayout(readings: readings, budget: budget)
        let parts = readings.map { $0.id.name + ", " + $0.spoken + ($0.stale ? ", stale reading" : "") }
        var summary = ["Open PromptFuel"] + parts
        if layout.hiddenCount > 0 { summary.append("\(layout.hiddenCount) more in the popup") }
        accessibilitySummary = summary.joined(separator: ". ")
        invalidateIntrinsicContentSize()
        frame.size = intrinsicContentSize
        effectiveAppearance.performAsCurrentDrawingAppearance { rebuildIndicators() }
        needsDisplay = true
        if animated { animate() }
    }

    private func rebuildIndicators() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        indicators.forEach { $0.removeFromSuperlayer() }
        indicators.removeAll()
        for slot in layout.slots {
            let reading = slot.reading
            let glyph = CALayer()
            glyph.frame = CGRect(x: slot.x, y: floor((bounds.height - PinID.markSize) / 2),
                                 width: PinID.markSize, height: PinID.markSize)
            glyph.backgroundColor = reading.id.color.cgColor
            let mask = CALayer()
            mask.frame = glyph.bounds
            mask.contents = symbols[reading.id.brand]
            mask.contentsGravity = .resizeAspect
            glyph.mask = mask
            layer?.addSublayer(glyph)
            indicators.append(glyph)
            if let percent = reading.remaining, percent.isFinite {
                let chip = CAShapeLayer()
                chip.frame = CGRect(x: slot.x + PinID.discOffset, y: floor((bounds.height - PinID.discSize) / 2),
                                    width: PinID.discSize, height: PinID.discSize)
                let circle = chip.bounds.insetBy(dx: 1, dy: 1)
                let center = CGPoint(x: circle.midX, y: circle.midY)
                let arc = CGMutablePath()
                arc.addEllipse(in: circle)
                chip.path = arc
                chip.fillColor = NSColor.clear.cgColor
                chip.strokeColor = NSColor.labelColor.cgColor
                chip.lineWidth = 1.25
                if reading.stale { chip.lineDashPattern = [1.5, 1.5] }
                let sector = CAShapeLayer()
                let fill = CGMutablePath()
                fill.move(to: center)
                let fraction = min(max(percent, 0), 100) / 100
                if fraction > 0 {
                    fill.addArc(center: center, radius: circle.width / 2, startAngle: .pi / 2,
                                endAngle: .pi / 2 - fraction * 2 * .pi, clockwise: true)
                }
                fill.closeSubpath()
                sector.path = fill
                sector.fillColor = chip.strokeColor
                chip.addSublayer(sector)
                layer?.addSublayer(chip)
                indicators.append(chip)
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance { rebuildIndicators() }
        needsDisplay = true
    }

    func animate(reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        stopAnimation()
        guard !reduceMotion, window?.isVisible == true, !isHiddenOrHasHiddenAncestor else { return }
        for indicator in indicators {
            let pulse = CAKeyframeAnimation(keyPath: "opacity")
            pulse.values = [1, 0.58, 1]
            pulse.duration = 0.74
            indicator.add(pulse, forKey: "refresh")
            if indicator is CAShapeLayer {
                let settle = CABasicAnimation(keyPath: "transform.rotation.z")
                settle.fromValue = -0.65
                settle.toValue = 0
                settle.duration = 0.74
                settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
                indicator.add(settle, forKey: "settle")
            }
        }
        let cleanup = DispatchWorkItem { [weak self] in self?.stopAnimation() }
        animationCleanup = cleanup
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: cleanup)
    }

    var hasAnimation: Bool { indicators.contains { !($0.animationKeys() ?? []).isEmpty } }
    var loadedGlyphCount: Int { PinID.allCases.filter { symbols[$0.brand] != nil }.count }

    func stopAnimation() {
        animationCleanup?.cancel()
        animationCleanup = nil
        for indicator in indicators { indicator.removeAllAnimations() }
    }

    override func viewDidHide() {
        super.viewDidHide()
        stopAnimation()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if layout.slots.isEmpty {
            write("PF", x: 3, y: 4, font: PinID.valueFont)
            return
        }
        for slot in layout.slots {
            let reading = slot.reading
            let textX = slot.x + (reading.remaining == nil ? PinID.discOffset : PinID.percentOffset)
            write(reading.value, x: textX, y: 3.8, font: PinID.valueFont)
        }
    }

    private func write(_ text: String, x: CGFloat, y: CGFloat, font: NSFont) {
        (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [.font: font, .foregroundColor: NSColor.labelColor])
    }
}
