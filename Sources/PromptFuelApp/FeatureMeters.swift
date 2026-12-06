import Accessibility
import AppKit
import PromptFuelCore
import SwiftUI

@MainActor
enum ProviderMarks {
    static let images: [String: NSImage] = {
        var images = [String: NSImage]()
        for name in Set(PinID.allCases.map(\.brand)) {
            guard let url = Bundle.module.url(forResource: "ProviderIcon-" + name, withExtension: "svg"),
                  let image = NSImage(contentsOf: url) else { continue }
            image.isTemplate = true
            images[name] = image
        }
        return images
    }()
}

struct ProviderMark: View {
    let id: PinID

    var body: some View {
        if let image = ProviderMarks.images[id.brand] {
            Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
                .frame(width: 15, height: 15).foregroundStyle(Color(nsColor: id.color))
                .accessibilityHidden(true)
        }
    }
}

struct SubscriptionOverviewRow: View {
    let id: PinID
    let title: String
    let value: String
    let remaining: Double?
    var paceMark: Double? = nil
    var status: String? = nil
    var credits: String? = nil
    var estimated = false

    var body: some View {
        HStack(spacing: 8) {
            ProviderMark(id: id).frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                if status != nil || credits != nil {
                    Text([status, credits].compactMap { $0 }.joined(separator: " · "))
                        .font(.callout).foregroundStyle(.primary.opacity(0.76))
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            QuotaBar(remaining: remaining, expected: paceMark, color: Color(nsColor: id.color), estimated: estimated)
                .frame(width: 52)
                .opacity(remaining == nil ? 0 : 1)
            Text(value).font(.body.weight(.semibold)).monospacedDigit()
                .lineLimit(1).frame(width: 66, alignment: .trailing)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct DetailAllowanceMeter: View {
    let title: String
    let id: PinID
    let value: String
    let percent: Double?
    let detail: String

    var body: some View {
        let color = Color(nsColor: id.color)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                ProviderMark(id: id)
                Text(title).fontWeight(.semibold)
                Spacer(minLength: 4)
                Text(value).fontWeight(.semibold).monospacedDigit()
                    .foregroundStyle(percent == nil ? Color.secondary : color)
            }
            QuotaBar(remaining: percent, color: color)
            Text(detail).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct GrokBotMeter: View {
    let reading: CursorBotAllowance?
    let status: SourceStatus?
    let now: Date
    var connect: (() -> Void)?
    var connectionNotice: String?
    var connecting = false

    var body: some View {
        let bot = GrokBotPresentation(reading: reading, status: status, now: now)
        VStack(alignment: .leading, spacing: 2) {
            DetailAllowanceMeter(title: "Grok Bot", id: .grok, value: bot.detailValue, percent: bot.remaining, detail: bot.detail)
                .accessibilityIdentifier("PromptFuel.grokBotAllowance")
            if bot.remaining == nil || Display.isStale(status, now: now) {
                HStack(spacing: 10) {
                    if let connect, CursorBotDashboard.needsPermission(status?.message) {
                        Button(connecting ? "Connecting…" : "Connect Cursor…", action: connect)
                            .buttonStyle(.link).disabled(connecting)
                            .accessibilityHint("Authorize PromptFuel to read the selected Cursor sign-in from Keychain.")
                    }
                    Link("Open Cursor usage", destination: URL(string: "https://cursor.com/dashboard?tab=usage")!)
                }.font(.caption)
            }
            if let connectionNotice {
                Text(connectionNotice).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: connectionNotice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
    }
}
