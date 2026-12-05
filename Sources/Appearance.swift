import SwiftUI

struct StudioAppearance {
    static let officialAccent = 0xF75987
    static let preferenceKey = "appearance.accent"

    static func color(_ rgb: Int) -> Color {
        Color(red: Double((rgb >> 16) & 255) / 255,
              green: Double((rgb >> 8) & 255) / 255,
              blue: Double(rgb & 255) / 255)
    }

    static func rgb(_ color: Color) -> Int? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        func byte(_ value: CGFloat) -> Int { Int((min(1, max(0, value)) * 255).rounded()) }
        return (byte(red) << 16) | (byte(green) << 8) | byte(blue)
    }
}

struct AppearanceSettings: View {
    @AppStorage(StudioAppearance.preferenceKey) private var accent = StudioAppearance.officialAccent
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Appearance") {
                    ColorPicker("Accent color", selection: Binding(
                        get: { StudioAppearance.color(accent) },
                        set: { if let value = StudioAppearance.rgb($0) { accent = value } }
                    ), supportsOpacity: false)
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 4).fill(.tint).frame(width: 24, height: 24)
                        Text("Preview")
                        Spacer()
                        Image(systemName: "waveform").foregroundStyle(.tint)
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                    }
                    Button("Let’s Sing Accent", systemImage: "arrow.counterclockwise") {
                        accent = StudioAppearance.officialAccent
                    }
                }
            }
            .tint(StudioAppearance.color(accent))
            .scrollContentBackground(.hidden)
            .background(.black)
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
