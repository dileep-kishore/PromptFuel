import SwiftUI

struct SectionLabel: View {
    let title: String
    var detail = ""
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title.uppercased()).font(.caption.weight(.semibold)).tracking(0.5)
            Spacer()
            if !detail.isEmpty { Text(detail).font(.caption).multilineTextAlignment(.trailing) }
        }
        .foregroundStyle(.secondary)
        .padding(.top, 10)
    }
}

struct InfoRow: View {
    let title: String
    let value: String
    var detail: String?
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 2)
            Text(value).fontWeight(.medium).monospacedDigit().multilineTextAlignment(.trailing)
        }
        .font(.callout)
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}

struct QuotaBar: View {
    let remaining: Double?
    var expected: Double? = nil
    let color: Color
    var estimated = false
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                if let remaining, remaining.isFinite {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(color.opacity(estimated ? 0.78 : 1))
                        .frame(width: g.size.width * min(max(remaining, 0), 100) / 100)
                } else {
                    Capsule().strokeBorder(Color.secondary.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                }
                if let expected {
                    Capsule().fill(Color(nsColor: .textBackgroundColor)).frame(width: 4, height: 9)
                        .overlay { Capsule().fill(Color.primary).frame(width: 1.5, height: 7) }
                        .offset(x: max(0, (g.size.width - 4) * expected))
                }
            }.frame(maxHeight: .infinity)
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}
