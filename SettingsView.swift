import SwiftUI
import WidgetKit

private struct CityOption: Identifiable {
    let id: String
    let name: String
    let zone: String
}

private let cityOptions: [CityOption] = [
    CityOption(id: "amsterdam",    name: "Amsterdam",     zone: "Europe/Amsterdam"),
    CityOption(id: "athens",       name: "Athens",        zone: "Europe/Athens"),
    CityOption(id: "bangkok",      name: "Bangkok",       zone: "Asia/Bangkok"),
    CityOption(id: "berlin",       name: "Berlin",        zone: "Europe/Berlin"),
    CityOption(id: "bogota",       name: "Bogotá",        zone: "America/Bogota"),
    CityOption(id: "buenosaires",  name: "Buenos Aires",  zone: "America/Argentina/Buenos_Aires"),
    CityOption(id: "cairo",        name: "Cairo",         zone: "Africa/Cairo"),
    CityOption(id: "chicago",      name: "Chicago",       zone: "America/Chicago"),
    CityOption(id: "delhi",        name: "Delhi",         zone: "Asia/Kolkata"),
    CityOption(id: "dubai",        name: "Dubai",         zone: "Asia/Dubai"),
    CityOption(id: "dublin",       name: "Dublin",        zone: "Europe/Dublin"),
    CityOption(id: "hongkong",     name: "Hong Kong",     zone: "Asia/Hong_Kong"),
    CityOption(id: "istanbul",     name: "Istanbul",      zone: "Europe/Istanbul"),
    CityOption(id: "jakarta",      name: "Jakarta",       zone: "Asia/Jakarta"),
    CityOption(id: "johannesburg", name: "Johannesburg",  zone: "Africa/Johannesburg"),
    CityOption(id: "lagos",        name: "Lagos",         zone: "Africa/Lagos"),
    CityOption(id: "lima",         name: "Lima",          zone: "America/Lima"),
    CityOption(id: "lisbon",       name: "Lisbon",        zone: "Europe/Lisbon"),
    CityOption(id: "london",       name: "London",        zone: "Europe/London"),
    CityOption(id: "losangeles",   name: "Los Angeles",   zone: "America/Los_Angeles"),
    CityOption(id: "madrid",       name: "Madrid",        zone: "Europe/Madrid"),
    CityOption(id: "mexicocity",   name: "Mexico City",   zone: "America/Mexico_City"),
    CityOption(id: "moscow",       name: "Moscow",        zone: "Europe/Moscow"),
    CityOption(id: "nairobi",      name: "Nairobi",       zone: "Africa/Nairobi"),
    CityOption(id: "newyork",      name: "New York",      zone: "America/New_York"),
    CityOption(id: "paris",        name: "Paris",         zone: "Europe/Paris"),
    CityOption(id: "rome",         name: "Rome",          zone: "Europe/Rome"),
    CityOption(id: "santiago",     name: "Santiago",      zone: "America/Santiago"),
    CityOption(id: "saopaulo",     name: "São Paulo",     zone: "America/Sao_Paulo"),
    CityOption(id: "seoul",        name: "Seoul",         zone: "Asia/Seoul"),
    CityOption(id: "shanghai",     name: "Shanghai",      zone: "Asia/Shanghai"),
    CityOption(id: "singapore",    name: "Singapore",     zone: "Asia/Singapore"),
    CityOption(id: "stockholm",    name: "Stockholm",     zone: "Europe/Stockholm"),
    CityOption(id: "sydney",       name: "Sydney",        zone: "Australia/Sydney"),
    CityOption(id: "taipei",       name: "Taipei",        zone: "Asia/Taipei"),
    CityOption(id: "tokyo",        name: "Tokyo",         zone: "Asia/Tokyo"),
    CityOption(id: "toronto",      name: "Toronto",       zone: "America/Toronto"),
    CityOption(id: "warsaw",       name: "Warsaw",        zone: "Europe/Warsaw"),
    CityOption(id: "zurich",       name: "Zurich",        zone: "Europe/Zurich"),
]

struct SettingsView: View {
    private static let store = UserDefaults(suiteName: "group.samuel.NowPlaying")!

    @State private var fontSize: Double
    @State private var fontWeight: String
    @State private var fontFamily: String
    @State private var city1Label: String
    @State private var city1Zone: String
    @State private var city2Label: String
    @State private var city2Zone: String

    init() {
        let d = SettingsView.store
        let size = d.double(forKey: "clockFontSize")
        _fontSize   = State(wrappedValue: size == 0 ? 46 : size)
        _fontWeight = State(wrappedValue: d.string(forKey: "clockFontWeight") ?? "light")
        _fontFamily = State(wrappedValue: d.string(forKey: "clockFontFamily") ?? "system")
        _city1Label = State(wrappedValue: d.string(forKey: "city1Label") ?? "BER")
        _city1Zone  = State(wrappedValue: d.string(forKey: "city1Zone")  ?? "Europe/Berlin")
        _city2Label = State(wrappedValue: d.string(forKey: "city2Label") ?? "MDE")
        _city2Zone  = State(wrappedValue: d.string(forKey: "city2Zone")  ?? "America/Bogota")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Live preview
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                HStack(spacing: 0) {
                    Spacer()
                    clockBlock(time: formatted(ctx.date, zone: city1Zone), label: city1Label)
                    Spacer()
                    Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 38)
                    Spacer()
                    clockBlock(time: formatted(ctx.date, zone: city2Zone), label: city2Label)
                    Spacer()
                }
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial)
            }

            Divider()

            Form {
                Section("Font") {
                    HStack {
                        Slider(value: $fontSize, in: 28...60, step: 1)
                            .onChange(of: fontSize) { _, _ in save() }
                        Text("\(Int(fontSize)) pt")
                            .foregroundStyle(.secondary)
                            .frame(width: 46, alignment: .trailing)
                            .monospacedDigit()
                    }

                    Picker("Weight", selection: $fontWeight) {
                        Text("Thin").tag("thin")
                        Text("Light").tag("light")
                        Text("Regular").tag("regular")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: fontWeight) { _, _ in save() }

                    Picker("Style", selection: $fontFamily) {
                        Text("SF Pro").tag("system")
                        Text("SF Mono").tag("monospaced")
                        Text("New York").tag("serif")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: fontFamily) { _, _ in save() }
                }

                Section("Cities") {
                    cityRow(label: $city1Label, zone: $city1Zone)
                    cityRow(label: $city2Label, zone: $city2Zone)
                }
            }
            .formStyle(.grouped)

            Button(role: .destructive) {
                NSApplication.shared.terminate(nil)
            } label: {
                Text("Quit NowPlaying")
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .frame(width: 340)
    }

    private func clockBlock(time: String, label: String) -> some View {
        VStack(spacing: 2) {
            Text(time)
                .font(.system(size: fontSize * 0.52, weight: weight(), design: design()))
                .monospacedDigit()
            Text(label.uppercased())
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(2)
        }
    }

    private func cityRow(label: Binding<String>, zone: Binding<String>) -> some View {
        HStack(spacing: 8) {
            TextField("", text: label)
                .textFieldStyle(.roundedBorder)
                .frame(width: 54)
                .onChange(of: label.wrappedValue) { _, _ in save() }
            Picker("", selection: zone) {
                ForEach(cityOptions) { city in
                    Text(city.name).tag(city.zone)
                }
            }
            .onChange(of: zone.wrappedValue) { _, _ in save() }
        }
    }

    private func formatted(_ date: Date, zone: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        f.timeZone = TimeZone(identifier: zone) ?? .current
        return f.string(from: date)
    }

    private func weight() -> Font.Weight {
        switch fontWeight {
        case "thin":    return .thin
        case "regular": return .regular
        default:        return .light
        }
    }

    private func design() -> Font.Design {
        switch fontFamily {
        case "monospaced": return .monospaced
        case "serif":      return .serif
        default:           return .default
        }
    }

    private func save() {
        let d = SettingsView.store
        d.set(fontSize,   forKey: "clockFontSize")
        d.set(fontWeight, forKey: "clockFontWeight")
        d.set(fontFamily, forKey: "clockFontFamily")
        d.set(city1Label, forKey: "city1Label")
        d.set(city1Zone,  forKey: "city1Zone")
        d.set(city2Label, forKey: "city2Label")
        d.set(city2Zone,  forKey: "city2Zone")
        d.synchronize()
        WidgetCenter.shared.reloadAllTimelines()
    }
}
