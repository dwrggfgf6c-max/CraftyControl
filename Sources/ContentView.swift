import SwiftUI

struct ContentView: View {
    @EnvironmentObject var crafty: CraftyManager

    var body: some View {
        NavigationStack {
            Group {
                if crafty.state == .connected {
                    ControlView()
                } else {
                    ConnectView()
                }
            }
            .navigationTitle("CRAFTY+")
        }
    }
}

// MARK: - Obrazovka připojení
struct ConnectView: View {
    @EnvironmentObject var crafty: CraftyManager

    var body: some View {
        VStack(spacing: 24) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.system(size: 64))
                .foregroundStyle(.green)
            Text(statusText)
                .font(.title3)
                .multilineTextAlignment(.center)
            if crafty.state == .scanning || crafty.state == .connecting {
                ProgressView()
            }
            if let err = crafty.lastError {
                Text(err).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            if !crafty.found.isEmpty && (crafty.state == .scanning || crafty.state == .idle) {
                List(crafty.found) { d in
                    Button {
                        crafty.connect(to: d.id)
                    } label: {
                        HStack {
                            Image(systemName: d.likely ? "flame" : "dot.radiowaves.right")
                                .foregroundStyle(d.likely ? .green : .secondary)
                            VStack(alignment: .leading) {
                                Text(d.name).foregroundStyle(.primary)
                                if d.likely {
                                    Text("pravděpodobně CRAFTY+").font(.caption).foregroundStyle(.green)
                                }
                            }
                            Spacer()
                            Text("\(d.rssi) dBm").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .frame(maxHeight: 320)
                Text("Klepnutím na zařízení se připojíte.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if crafty.state == .idle {
                Button {
                    crafty.scan()
                } label: {
                    Label("Hledat CRAFTY+", systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            if crafty.state == .scanning {
                Button("Zastavit hledání") { crafty.stopScan() }
            }
            Spacer()
            Text("Zapněte vaporizér a mějte ho blízko telefonu. Pokud je připojený k počítači nebo jinému telefonu, nejdřív ho tam odpojte.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding()
    }

    private var statusText: String {
        switch crafty.state {
        case .bluetoothOff: return "Bluetooth je vypnutý.\nZapněte ho v Ovládacím centru."
        case .unauthorized: return "Aplikace nemá povolený Bluetooth.\nPovolte ho v Nastavení › Crafty."
        case .idle: return "Nepřipojeno"
        case .scanning: return "Hledám CRAFTY+…"
        case .connecting: return "Připojuji…"
        case .connected: return "Připojeno"
        }
    }
}

// MARK: - Ovládání
struct ControlView: View {
    @EnvironmentObject var crafty: CraftyManager
    @State private var brightness: Double = 100

    private let presets: [Double] = stride(from: 40.0, through: 210.0, by: 10.0).map { $0 }
    @State private var showDiag = false
    @AppStorage("appearance") private var appearance = 0
    @State private var holdTimer: Timer?
    @State private var holdStart: Date?
    @State private var lastSent = Date.distantPast
    @State private var localTarget: Double?
    private let autoOffChoices: [(String, Int)] = [
        ("1 min", 60), ("2 min", 120), ("3 min", 180), ("5 min", 300), ("10 min", 600)
    ]

    var body: some View {
        List {
            Section {
                VStack(spacing: 6) {
                    Text(fmt(crafty.currentTemp))
                        .font(.system(size: 64, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("aktuální teplota")
                        .foregroundStyle(.secondary)
                    if let b = crafty.battery {
                        Label("\(b) %", systemImage: batteryIcon(b))
                            .foregroundStyle(b <= 20 ? .red : .primary)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }

            Section("Základní teplota") {
                HStack {
                    tempButton("minus", -1)
                    Spacer()
                    Text(fmt(localTarget ?? crafty.targetTemp))
                        .font(.system(size: 40, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    Spacer()
                    tempButton("plus", +1)
                }
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(presets, id: \.self) { t in
                                Button("\(Int(t)) °C") { crafty.setTarget(t) }
                                    .buttonStyle(.bordered)
                                    .tint(Int(t) == Int(crafty.targetTemp ?? 0) ? .green : .gray)
                                    .id(Int(t))
                            }
                        }
                    }
                    .onAppear {
                        let t = Int(((crafty.targetTemp ?? 180) / 10).rounded() * 10)
                        proxy.scrollTo(min(max(t, 40), 210), anchor: .center)
                    }
                }
            }

            Section {
                Stepper(value: Binding(
                    get: { crafty.boostOffset ?? 15 },
                    set: { crafty.setBoost($0) }
                ), in: 0...30, step: 1) {
                    HStack {
                        Text("Booster")
                        Spacer()
                        Text("+\(Int(crafty.boostOffset ?? 15)) °C")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                if let t = crafty.targetTemp, let b = crafty.boostOffset {
                    LabeledContent("Booster", value: fmt(min(t + b, 210)))
                    LabeledContent("Superbooster", value: fmt(min(t + b + 15, 210)))
                }
            } header: {
                Text("Booster / Superbooster")
            } footer: {
                Text("Superbooster je vždy o 15 °C výš než Booster. Maximum je 210 °C.")
            }

            Section {
                HStack {
                    Button {
                        crafty.heater(on: true)
                    } label: {
                        Label("Zapnout", systemImage: "flame.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).tint(.orange)
                    Button {
                        crafty.heater(on: false)
                    } label: {
                        Label("Vypnout", systemImage: "power").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            } header: {
                Text("Ohřev")
            } footer: {
                Text("Pokud ohřev nereaguje, podívejte se dole do Diagnostiky, co hlásí řádky Ohřev zap/vyp.")
            }

            Section("Nastavení") {
                Picker("Vzhled", selection: $appearance) {
                    Text("Podle systému").tag(0)
                    Text("Světlý").tag(1)
                    Text("Tmavý").tag(2)
                }
                VStack(alignment: .leading) {
                    Text("Jas LED: \(Int(brightness)) %")
                    Slider(value: $brightness, in: 0...100, step: 10)
                        .onChange(of: brightness) { v in
                            // Posílat hned při posunu, ne až po puštění
                            if Int(v) != crafty.ledBrightness { crafty.setBrightness(Int(v)) }
                        }
                }
                Picker("Automatické vypnutí", selection: Binding(
                    get: { crafty.autoOffSeconds ?? 0 },
                    set: { crafty.setAutoOff($0) }
                )) {
                    if let s = crafty.autoOffSeconds, !autoOffChoices.contains(where: { $0.1 == s }) {
                        Text("\(s) s").tag(s)
                    }
                    if crafty.autoOffSeconds == nil { Text("–").tag(0) }
                    ForEach(autoOffChoices, id: \.1) { item in
                        Text(item.0).tag(item.1)
                    }
                }
            }

            Section("Zařízení") {
                LabeledContent("Název", value: crafty.deviceName)
                if let f = crafty.firmware { LabeledContent("Firmware", value: f) }
                if let f = crafty.firmwareBLE { LabeledContent("Firmware BLE", value: f) }
                if let h = crafty.useHours {
                    LabeledContent("Provozní doba",
                                   value: "\(h) h \(crafty.useMinutes.map { "\($0 % 60) min" } ?? "")")
                }
                Button("Obnovit údaje") { crafty.refresh() }
                DisclosureGroup("Diagnostika", isExpanded: $showDiag) {
                    ForEach(crafty.diagnostics(), id: \.0) { row in
                        VStack(alignment: .leading) {
                            Text(row.0).font(.caption.bold())
                            Text(row.1).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Button("Odpojit", role: .destructive) { crafty.disconnect() }
            }

            if let err = crafty.lastError {
                Section { Text(err).foregroundStyle(.red) }
            }
        }
        .onAppear { brightness = Double(crafty.ledBrightness ?? 100) }
        .onChange(of: crafty.ledBrightness) { v in
            if let v { brightness = Double(v) }
        }
        .refreshable { crafty.refresh() }
    }

    /// Tlačítko +/−: klepnutí = 1 °C, podržení = rychlá plynulá změna
    private func tempButton(_ icon: String, _ delta: Double) -> some View {
        Image(systemName: "\(icon).circle.fill")
            .font(.system(size: 44))
            .foregroundStyle(Color.accentColor)
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        if holdStart == nil { startHold(delta) }
                    }
                    .onEnded { _ in stopHold() }
            )
    }

    private func startHold(_ delta: Double) {
        holdStart = Date()
        step(delta)
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            Task { @MainActor in
                guard let start = holdStart else { return }
                let held = Date().timeIntervalSince(start)
                guard held > 0.5 else { return }        // krátké klepnutí = jen 1 °C
                step(held > 2.5 ? delta * 2 : delta)    // po 2,5 s ještě rychleji
            }
        }
    }

    private func step(_ delta: Double) {
        let current = localTarget ?? crafty.targetTemp ?? 180
        let t = min(max(current + delta, CraftyManager.minTemp), CraftyManager.maxTemp)
        localTarget = t
        // Do vaporizéru posílat nejvýš 3× za sekundu, poslední hodnota se pošle po puštění
        if Date().timeIntervalSince(lastSent) > 0.33 {
            crafty.setTarget(t)
            lastSent = Date()
        }
    }

    private func stopHold() {
        holdTimer?.invalidate()
        holdTimer = nil
        holdStart = nil
        if let t = localTarget { crafty.setTarget(t) }
        localTarget = nil
    }

    private func fmt(_ t: Double?) -> String {
        guard let t else { return "– °C" }
        return "\(Int(t.rounded())) °C"
    }

    private func batteryIcon(_ p: Int) -> String {
        switch p {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }
}
