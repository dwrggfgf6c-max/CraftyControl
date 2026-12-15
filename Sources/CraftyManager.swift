import Foundation
import CoreBluetooth

/// Komunikace s vaporizérem CRAFTY+ přes Bluetooth LE.
/// UUID a kódování převzaty z open-source projektu storz-rs (MIT).
enum CraftyUUID {
    static func make(_ short: String) -> CBUUID {
        CBUUID(string: "\(short)-4c45-4b43-4942-265a524f5453")
    }
    static let service1 = make("00000001")
    static let service2 = make("00000002")
    static let service3 = make("00000003")

    static let currentTemp   = make("00000011") // aktuální teplota ×10, u16 LE (notify)
    static let targetTemp    = make("00000021") // cílová teplota ×10, u16 LE
    static let useHours      = make("00000023") // provozní hodiny
    static let boostOffset   = make("00000031") // Booster offset ×10, u16 LE
    static let firmware      = make("00000032") // verze firmwaru (text)
    static let battery       = make("00000041") // stav akumulátoru v % (notify)
    static let ledBrightness = make("00000051") // jas LED 0–100
    static let autoOff       = make("00000061") // automatické vypnutí, sekundy
    static let autoOffNow    = make("00000071") // zbývající čas do vypnutí
    static let firmwareBLE   = make("00000072") // verze BLE firmwaru (text)
    static let heaterOn      = make("00000081")
    static let heaterOff     = make("00000091")
    static let useMinutes    = make("000001e3")

    static let names: [CBUUID: String] = [
        currentTemp: "Aktuální teplota", targetTemp: "Cílová teplota", useHours: "Provozní hodiny",
        boostOffset: "Booster", firmware: "Firmware", battery: "Baterie",
        ledBrightness: "Jas LED", autoOff: "Automatické vypnutí", autoOffNow: "Zbývá do vypnutí",
        firmwareBLE: "Firmware BLE", heaterOn: "Ohřev zap", heaterOff: "Ohřev vyp", useMinutes: "Provozní minuty"
    ]
}

@MainActor
final class CraftyManager: NSObject, ObservableObject {
    enum State: Equatable {
        case bluetoothOff, unauthorized, idle, scanning, connecting, connected
    }

    @Published var state: State = .idle
    @Published var deviceName: String = ""
    @Published var currentTemp: Double?
    @Published var targetTemp: Double?
    @Published var boostOffset: Double?
    @Published var battery: Int?
    @Published var ledBrightness: Int?
    @Published var autoOffSeconds: Int?
    @Published var autoOffRemaining: Int?
    @Published var firmware: String?
    @Published var firmwareBLE: String?
    @Published var useHours: Int?
    @Published var useMinutes: Int?
    @Published var lastError: String?
    @Published var found: [FoundDevice] = []
    /// Diagnostika: poslední výsledek zápisu pro každou funkci
    @Published var writeLog: [String: String] = [:]
    private let savedAutoOffKey = "savedAutoOffSeconds"

    struct FoundDevice: Identifiable, Equatable {
        let id: UUID
        var name: String
        var rssi: Int
        var likely: Bool
    }
    private var seen: [UUID: CBPeripheral] = [:]

    static let minTemp = 40.0
    static let maxTemp = 210.0

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var chars: [CBUUID: CBCharacteristic] = [:]
    private var pollTimer: Timer?
    private let savedIdKey = "lastCraftyIdentifier"

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - Veřejné ovládání

    func connect() {
        guard central.state == .poweredOn else { return }
        lastError = nil
        // Nejdřív zkusit naposledy použité zařízení
        if let idString = UserDefaults.standard.string(forKey: savedIdKey),
           let uuid = UUID(uuidString: idString),
           let known = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            startConnecting(known)
            // Pokud se do 6 s nepřipojí, začni hledat
            after(6) { [weak self] in
                guard let self, self.state == .connecting else { return }
                self.central.cancelPeripheralConnection(known)
                self.scan()
            }
            return
        }
        scan()
    }

    func scan() {
        guard central.state == .poweredOn else { return }
        state = .scanning
        found = []
        seen = [:]
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        after(30) { [weak self] in
            guard let self, self.state == .scanning else { return }
            self.central.stopScan()
            self.state = .idle
            if self.found.isEmpty {
                self.lastError = "Nenalezeno žádné zařízení. Zapněte vaporizér a odpojte ho od počítače."
            }
        }
    }

    func stopScan() {
        central.stopScan()
        if state == .scanning { state = .idle }
    }

    /// Ruční výběr zařízení ze seznamu
    func connect(to id: UUID) {
        guard let p = seen[id] else { return }
        central.stopScan()
        startConnecting(p)
    }

    func disconnect() {
        if let p = peripheral { central.cancelPeripheralConnection(p) }
    }

    func forgetDevice() {
        UserDefaults.standard.removeObject(forKey: savedIdKey)
        disconnect()
    }

    func setTarget(_ celsius: Double) {
        let c = min(max(celsius, Self.minTemp), Self.maxTemp)
        targetTemp = c
        write(CraftyUUID.targetTemp, u16: UInt16((c * 10).rounded()))
    }

    func setBoost(_ offset: Double) {
        let o = min(max(offset, 0), 30)
        boostOffset = o
        write(CraftyUUID.boostOffset, u16: UInt16((o * 10).rounded()))
    }

    func setBrightness(_ value: Int) {
        let v = min(max(value, 0), 100)
        ledBrightness = v
        write(CraftyUUID.ledBrightness, u16: UInt16(v))
    }

    func setAutoOff(_ seconds: Int) {
        autoOffSeconds = seconds
        // Zapamatovat a posílat při každém připojení
        UserDefaults.standard.set(seconds, forKey: savedAutoOffKey)
        write(CraftyUUID.autoOff, u16: UInt16(clamping: seconds))
    }

    func heater(on: Bool) {
        write(on ? CraftyUUID.heaterOn : CraftyUUID.heaterOff, bytes: [0x00])
    }

    func refresh() {
        for uuid in [CraftyUUID.currentTemp, CraftyUUID.targetTemp, CraftyUUID.boostOffset,
                     CraftyUUID.battery, CraftyUUID.ledBrightness, CraftyUUID.autoOff,
                     CraftyUUID.autoOffNow, CraftyUUID.firmware, CraftyUUID.firmwareBLE,
                     CraftyUUID.useHours, CraftyUUID.useMinutes] {
            if let c = chars[uuid], c.properties.contains(.read) {
                peripheral?.readValue(for: c)
            }
        }
    }

    // MARK: - Interní

    private func after(_ seconds: Double, _ body: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            body()
        }
    }

    private func startConnecting(_ p: CBPeripheral) {
        peripheral = p
        p.delegate = self
        deviceName = p.name ?? "CRAFTY+"
        state = .connecting
        central.connect(p, options: nil)
    }

    private func write(_ uuid: CBUUID, u16 value: UInt16) {
        write(uuid, bytes: [UInt8(value & 0xff), UInt8(value >> 8)])
    }

    private func write(_ uuid: CBUUID, bytes: [UInt8]) {
        let fname = CraftyUUID.names[uuid] ?? uuid.uuidString
        guard let p = peripheral, let c = chars[uuid] else {
            showError("\(fname): funkce není na tomto zařízení dostupná.")
            writeLog[fname] = "nedostupné"
            return
        }
        // Stejně jako ostatní ovladače posílat bez potvrzení, pokud to zařízení umí
        let type: CBCharacteristicWriteType =
            c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        p.writeValue(Data(bytes), for: c, type: type)
        writeLog[fname] = "odesláno (\(type == .withoutResponse ? "bez potvrzení" : "s potvrzením"))"
        // Po zápisu hodnotu znovu načíst pro kontrolu
        let canRead = c.properties.contains(.read)
        after(0.3) { [weak self] in
            guard canRead, let self, let ch = self.chars[uuid] else { return }
            self.peripheral?.readValue(for: ch)
        }
    }

    func showError(_ text: String) {
        lastError = text
        after(8) { [weak self] in
            if self?.lastError == text { self?.lastError = nil }
        }
    }

    /// Popis vlastností charakteristik pro diagnostiku
    func diagnostics() -> [(String, String)] {
        CraftyUUID.names.sorted { $0.value < $1.value }.map { (uuid, name) in
            guard let c = chars[uuid] else { return (name, "chybí") }
            var f: [String] = []
            if c.properties.contains(.read) { f.append("čtení") }
            if c.properties.contains(.write) { f.append("zápis") }
            if c.properties.contains(.writeWithoutResponse) { f.append("zápis bez potvrzení") }
            if c.properties.contains(.notify) { f.append("oznámení") }
            let log = writeLog[name].map { " · \($0)" } ?? ""
            return (name, f.joined(separator: ", ") + log)
        }
    }

    private static func u16(_ d: Data) -> Int? {
        guard d.count >= 2 else { return d.first.map(Int.init) }
        return Int(d[d.startIndex]) | (Int(d[d.startIndex + 1]) << 8)
    }

    private func handle(_ uuid: CBUUID, _ data: Data) {
        switch uuid {
        case CraftyUUID.currentTemp:   if let v = Self.u16(data) { currentTemp = Double(v) / 10 }
        case CraftyUUID.targetTemp:    if let v = Self.u16(data) { targetTemp = Double(v) / 10 }
        case CraftyUUID.boostOffset:   if let v = Self.u16(data) { boostOffset = Double(v) / 10 }
        case CraftyUUID.battery:       if let v = Self.u16(data) { battery = min(v, 100) }
        case CraftyUUID.ledBrightness: if let v = Self.u16(data) { ledBrightness = v }
        case CraftyUUID.autoOff:       if let v = Self.u16(data) { autoOffSeconds = v }
        case CraftyUUID.autoOffNow:    if let v = Self.u16(data) { autoOffRemaining = v }
        case CraftyUUID.useHours:      if let v = Self.u16(data) { useHours = v }
        case CraftyUUID.useMinutes:    if let v = Self.u16(data) { useMinutes = v }
        case CraftyUUID.firmware:      firmware = Self.text(data)
        case CraftyUUID.firmwareBLE:   firmwareBLE = Self.text(data)
        default: break
        }
    }

    private static func text(_ d: Data) -> String {
        String(decoding: d.filter { $0 != 0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func reset() {
        pollTimer?.invalidate(); pollTimer = nil
        chars = [:]
        peripheral = nil
        currentTemp = nil; targetTemp = nil; boostOffset = nil; battery = nil
        ledBrightness = nil; autoOffSeconds = nil; autoOffRemaining = nil
    }
}

// MARK: - CBCentralManagerDelegate
extension CraftyManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let s = central.state
        MainActor.assumeIsolated {
            switch s {
            case .poweredOn:
                state = .idle
                connect()
            case .unauthorized:
                state = .unauthorized
            default:
                state = .bluetoothOff
                reset()
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                    advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = (advName ?? peripheral.name ?? "").uppercased()
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let serviceMatch = services.contains(CraftyUUID.service1)
            || services.contains(CraftyUUID.service2)
            || services.contains(CraftyUUID.service3)
        // CRAFTY+ se hlásí jako "STORZ&BICKEL", starší jako "S&B CRAFTY"
        let nameMatch = name.contains("CRAFTY") || name.contains("STORZ")
            || name.contains("BICKEL") || name.hasPrefix("S&B")
        let likely = serviceMatch || nameMatch
        let displayName = advName ?? peripheral.name ?? ""
        let rssi = RSSI.intValue
        MainActor.assumeIsolated {
            guard state == .scanning else { return }
            seen[peripheral.identifier] = peripheral
            // Do seznamu jen zařízení s názvem (nebo pravděpodobný vaporizér)
            guard likely || !displayName.isEmpty else { return }
            let item = FoundDevice(id: peripheral.identifier,
                                   name: displayName.isEmpty ? "Neznámé zařízení" : displayName,
                                   rssi: rssi, likely: likely)
            if let i = found.firstIndex(where: { $0.id == item.id }) {
                found[i] = item
            } else {
                found.append(item)
            }
            found.sort { ($0.likely ? 1 : 0, $0.rssi) > ($1.likely ? 1 : 0, $1.rssi) }
            // Jediný pravděpodobný vaporizér -> připojit automaticky
            if likely && found.filter({ $0.likely }).count == 1 {
                central.stopScan()
                startConnecting(peripheral)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        MainActor.assumeIsolated {
            UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: savedIdKey)
            state = .connected
            peripheral.discoverServices(nil)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            showError("Připojení se nezdařilo: \(error?.localizedDescription ?? "neznámá chyba")")
            reset()
            state = .idle
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
                                    error: Error?) {
        MainActor.assumeIsolated {
            reset()
            if central.state == .poweredOn { state = .idle }
        }
    }
}

// MARK: - CBPeripheralDelegate
extension CraftyManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            for s in peripheral.services ?? [] {
                peripheral.discoverCharacteristics(nil, for: s)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        MainActor.assumeIsolated {
            for c in service.characteristics ?? [] {
                chars[c.uuid] = c
                if c.uuid == CraftyUUID.autoOff,
                   let saved = UserDefaults.standard.object(forKey: savedAutoOffKey) as? Int {
                    let v = UInt16(clamping: saved)
                    peripheral.writeValue(Data([UInt8(v & 0xff), UInt8(v >> 8)]), for: c,
                        type: c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse)
                }
                if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                    peripheral.setNotifyValue(true, for: c)
                }
                if c.properties.contains(.read) {
                    peripheral.readValue(for: c)
                }
            }
            if pollTimer == nil {
                // Pravidelné obnovení hodnot pro případ, že zařízení neposílá notifikace
                pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        for uuid in [CraftyUUID.currentTemp, CraftyUUID.battery, CraftyUUID.autoOffNow] {
                            if let c = self.chars[uuid], c.properties.contains(.read) {
                                self.peripheral?.readValue(for: c)
                            }
                        }
                    }
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let uuid = characteristic.uuid
        MainActor.assumeIsolated {
            handle(uuid, data)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        let fname = CraftyUUID.names[characteristic.uuid] ?? characteristic.uuid.uuidString
        let msg = error?.localizedDescription
        MainActor.assumeIsolated {
            if let msg {
                writeLog[fname] = "CHYBA: \(msg)"
                showError("\(fname): zařízení zápis odmítlo (\(msg)).")
            } else {
                writeLog[fname] = "potvrzeno zařízením"
            }
        }
    }
}
