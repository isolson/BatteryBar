import SwiftUI
import AppKit

struct MenuBarDisplayModel: Equatable, Sendable {
    let deliveringText: String?
    let socPercent: Int
    let consumptionText: String

    init(_ reading: BatteryReading) {
        self.deliveringText = reading.externalConnected
            ? BatteryFormatters.formatWattsNumber(reading.deliveringWatts, rounded: true)
            : nil
        self.socPercent = reading.socPercent
        self.consumptionText = BatteryFormatters.formatWattsNumber(reading.consumptionWatts, rounded: true)
    }

    var accessibilityDescription: String {
        var parts: [String] = []
        if let deliveringText {
            parts.append(deliveringText == "--" ? "Charger unavailable" : "Charger \(deliveringText) watts")
        }
        parts.append("Battery \(socPercent) percent")
        parts.append(consumptionText == "--" ? "System power unavailable" : "Using \(consumptionText) watts")
        return parts.joined(separator: ", ")
    }
}

enum MenuBarRenderer {
    static func renderLabel(_ reading: BatteryReading) -> NSImage {
        renderLabel(MenuBarDisplayModel(reading))
    }

    static func renderLabel(_ model: MenuBarDisplayModel) -> NSImage {
        let str = attributedString(for: model)
        let size = str.size()
        let logicalSize = NSSize(width: ceil(size.width), height: 18)

        // Draw lazily at the target display's backing scale so multi-monitor
        // setups stay sharp without pre-allocating a fixed-DPI bitmap.
        let image = NSImage(size: logicalSize, flipped: false) { _ in
            str.draw(at: NSPoint(x: 0, y: 1))
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = model.accessibilityDescription
        return image
    }

    private static func attributedString(for model: MenuBarDisplayModel) -> NSAttributedString {
        let str = NSMutableAttributedString()

        let numFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        let unitFont = NSFont.systemFont(ofSize: 6, weight: .regular)

        let numAttrs: [NSAttributedString.Key: Any] = [
            .font: numFont,
            .baselineOffset: 0
        ]
        let unitAttrs: [NSAttributedString.Key: Any] = [
            .font: unitFont,
            .baselineOffset: 1
        ]

        if let deliveringText = model.deliveringText {
            str.append(NSAttributedString(string: deliveringText, attributes: numAttrs))
            str.append(NSAttributedString(string: "w", attributes: unitAttrs))
            str.append(NSAttributedString(string: " \u{2192} ", attributes: numAttrs))
        }

        str.append(NSAttributedString(string: "\(model.socPercent)", attributes: numAttrs))
        str.append(NSAttributedString(string: "%", attributes: unitAttrs))

        str.append(NSAttributedString(string: " \u{2192} ", attributes: numAttrs))
        str.append(NSAttributedString(string: model.consumptionText, attributes: numAttrs))
        str.append(NSAttributedString(string: "w", attributes: unitAttrs))
        return str
    }
}
