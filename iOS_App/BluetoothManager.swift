import Foundation
import CoreBluetooth

struct TrajectoryPoint: Identifiable {
    let id = UUID()
    let y: Double
    let dxCm: Double
    let velocity: Double
    let phase: String
}

struct LiftRep: Identifiable {
    let id = UUID()
    let liftName: String
    let velocity: Double
    let rpe: Double
    var deviationCm: Double? = nil
    var trajectoryPoints: [TrajectoryPoint] = []
    let timestamp = Date()
}

class BluetoothManager: NSObject, ObservableObject {
    
    // UUIDs
    let serviceUUID = CBUUID(string: "4fafc201-1fb5-459e-8fcc-c5c9c331914b")
    let dataCharUUID = CBUUID(string: "beb5483e-36e1-4688-b7f5-ea07361b26a8")
    let cmdCharUUID = CBUUID(string: "5a7d3c90-951d-444a-8f5b-11c500732890")
    let pathCharUUID = CBUUID(string: "beb5483e-36e1-4688-b7f5-ea07361b26aa")
    
    @Published var isConnected = false
    @Published var currentVelocity: Double = 0.0
    @Published var currentRPE: Double = 0.0
    @Published var currentDeviationCm: Double = 0.0
    @Published var currentLift: String = "Deadlift"
    @Published var isLeftSleeveMirrored: Bool = false
    
    @Published var isTrackingSet = false
    @Published var setReps: [LiftRep] = []
    @Published var historyReps: [LiftRep] = []
    
    private var centralManager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var dataCharacteristic: CBCharacteristic?
    private var cmdCharacteristic: CBCharacteristic?
    private var pathCharacteristic: CBCharacteristic?
    private var pendingTrajectory: [TrajectoryPoint]? = nil
    private var pendingTrajectoryDate: Date? = nil
    
    private static let repMatchWindowSeconds: TimeInterval = 2.5
    private static let numberRegex = try! NSRegularExpression(pattern: "([+-]?\\d+(?:\\.\\d+)?)")
    private static let devPrefixRegex = try! NSRegularExpression(pattern: "^DEV\\s*:", options: [.caseInsensitive])
    
    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }
    
    func toggleConnection() {
        if isConnected {
            if let peripheral = peripheral {
                centralManager.cancelPeripheralConnection(peripheral)
            }
            return
        }
        
        if let existing = peripheral, existing.state == .connecting || existing.state == .connected {
            centralManager.cancelPeripheralConnection(existing)
            return
        }
        
        if centralManager.state == .poweredOn {
            if centralManager.isScanning {
                centralManager.stopScan()
            } else {
                centralManager.scanForPeripherals(withServices: [serviceUUID], options: nil)
            }
        }
    }
    
    func sendLiftCommand(liftName: String) {
        guard let peripheral = peripheral,
              peripheral.state == .connected,
              let cmdChar = cmdCharacteristic else { return }
        
        let cmdString: String
        switch liftName.lowercased() {
        case "squat": cmdString = "CMD:SL:SQ"
        case "bench": cmdString = "CMD:SL:BP"
        default: cmdString = "CMD:SL:DL"
        }
        
        guard let data = cmdString.data(using: .utf8) else { return }
        let writeType: CBCharacteristicWriteType
        if cmdChar.properties.contains(.writeWithoutResponse) && peripheral.canSendWriteWithoutResponse {
            writeType = .withoutResponse
        } else if cmdChar.properties.contains(.write) {
            writeType = .withResponse
        } else {
            return
        }
        
        let maxLen = peripheral.maximumWriteValueLength(for: writeType)
        guard data.count <= maxLen else {
            print("[VBT] Command exceeds ATT MTU limit (\(data.count) > \(maxLen) B)")
            return
        }
        
        peripheral.writeValue(data, for: cmdChar, type: writeType)
        print("[VBT] Sent command: \(cmdString)")
    }
    
    private func resetConnectionState() {
        if centralManager.isScanning {
            centralManager.stopScan()
        }
        peripheral?.delegate = nil
        peripheral = nil
        dataCharacteristic = nil
        cmdCharacteristic = nil
        pathCharacteristic = nil
        pendingTrajectory = nil
        pendingTrajectoryDate = nil
        isConnected = false
    }
    
    private static func extractNumber(from string: String) -> Double? {
        let range = NSRange(string.startIndex..., in: string)
        guard let match = numberRegex.firstMatch(in: string, range: range),
              let valueRange = Range(match.range(at: 1), in: string),
              let parsed = Double(string[valueRange]),
              parsed.isFinite else {
            return nil
        }
        return parsed
    }
    
    private static func parseFiniteDouble(_ token: Substring) -> Double? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let value = Double(trimmed), value.isFinite else {
            return nil
        }
        return value
    }
    
    private static func parsePathPoints(_ stringValue: String, mirrorSign: Double) -> [TrajectoryPoint]? {
        let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("PATH|") else { return nil }
        let segments = trimmed.components(separatedBy: "|")
        var eccRaw: String? = nil
        var conRaw: String? = nil
        
        for seg in segments.dropFirst() {
            if seg.hasPrefix("E:") {
                eccRaw = String(seg.dropFirst(2))
            } else if seg.hasPrefix("C:") {
                conRaw = String(seg.dropFirst(2))
            }
        }
        
        var points: [TrajectoryPoint] = []
        
        if let eccRaw = eccRaw, !eccRaw.isEmpty {
            for tok in eccRaw.split(separator: ";", omittingEmptySubsequences: true) {
                let fields = tok.split(separator: ",", omittingEmptySubsequences: false)
                let vals = fields.compactMap(parseFiniteDouble)
                guard vals.count == fields.count, vals.count >= 2 else { continue }
                
                let yPct = vals[0]
                let dxMm = vals[1]
                guard yPct >= -5.0 && yPct <= 105.0 && abs(dxMm) <= 600.0 else { continue }
                
                let y = min(1.0, max(0.0, yPct / 100.0))
                let dxCm = min(50.0, max(-50.0, dxMm / 10.0)) * mirrorSign
                points.append(TrajectoryPoint(y: y, dxCm: dxCm, velocity: 0.0, phase: "ecc"))
            }
        }
        
        if let conRaw = conRaw, !conRaw.isEmpty {
            for tok in conRaw.split(separator: ";", omittingEmptySubsequences: true) {
                let fields = tok.split(separator: ",", omittingEmptySubsequences: false)
                let vals = fields.compactMap(parseFiniteDouble)
                guard vals.count == fields.count, vals.count >= 3 else { continue }
                
                let yPct = vals[0]
                let dxMm = vals[1]
                let vCms = vals[2]
                guard yPct >= -5.0 && yPct <= 105.0 && abs(dxMm) <= 600.0 && vCms >= -10.0 && vCms <= 600.0 else { continue }
                
                let y = min(1.0, max(0.0, yPct / 100.0))
                let dxCm = min(50.0, max(-50.0, dxMm / 10.0)) * mirrorSign
                let velocity = min(5.0, max(0.0, vCms / 100.0))
                points.append(TrajectoryPoint(y: y, dxCm: dxCm, velocity: velocity, phase: "con"))
            }
        }
        
        guard points.count >= 2 else { return nil }
        return points
    }
    
    private func handleIncomingData(_ stringValue: String) {
        // Format: "Deadlift | 0.45 m/s | RPE: 8.5" or "Deadlift | 0.45 m/s | RPE: 8.5 | DEV: 2.4cm"
        let trimmed = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.contains("|") else { return }
        
        let parts = trimmed.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count >= 3 else { return }
        
        let lift = parts[0]
        guard !lift.isEmpty,
              let velocity = Self.extractNumber(from: parts[1]),
              velocity.isFinite, velocity >= 0.0, velocity <= 10.0,
              let rpe = Self.extractNumber(from: parts[2]),
              rpe.isFinite, rpe >= 1.0, rpe <= 10.0 else {
            return
        }
        
        var deviationCm: Double? = nil
        for extra in parts.dropFirst(3) {
            let fullRange = NSRange(extra.startIndex..., in: extra)
            if Self.devPrefixRegex.firstMatch(in: extra, range: fullRange) != nil,
               let parsedDev = Self.extractNumber(from: extra),
               parsedDev.isFinite {
                deviationCm = max(0.0, min(50.0, parsedDev))
            }
        }
        
        var rep = LiftRep(liftName: lift, velocity: velocity, rpe: rpe, deviationCm: deviationCm)
        
        DispatchQueue.main.async {
            let now = Date()
            if let pending = self.pendingTrajectory,
               let pendingDate = self.pendingTrajectoryDate {
                let elapsed = now.timeIntervalSince(pendingDate)
                if elapsed >= -1.0 && elapsed < Self.repMatchWindowSeconds {
                    rep.trajectoryPoints = pending
                    if rep.deviationCm == nil, let maxDev = pending.map({ abs($0.dxCm) }).max() {
                        rep.deviationCm = maxDev
                    }
                }
                self.pendingTrajectory = nil
                self.pendingTrajectoryDate = nil
            }
            
            self.currentLift = lift
            self.currentVelocity = velocity
            self.currentRPE = rpe
            if let dev = rep.deviationCm {
                self.currentDeviationCm = dev
            }
            
            if self.isTrackingSet {
                self.setReps.append(rep)
            }
            self.historyReps.insert(rep, at: 0)
        }
    }
    
    private func handleIncomingPathData(_ stringValue: String) {
        DispatchQueue.main.async {
            let mirrorSign = self.isLeftSleeveMirrored ? -1.0 : 1.0
            guard let points = Self.parsePathPoints(stringValue, mirrorSign: mirrorSign) else { return }
            let now = Date()
            
            if let first = self.historyReps.first,
               now.timeIntervalSince(first.timestamp) >= -1.0,
               now.timeIntervalSince(first.timestamp) < Self.repMatchWindowSeconds,
               first.trajectoryPoints.isEmpty {
                self.historyReps[0].trajectoryPoints = points
                let computedDev = points.map { abs($0.dxCm) }.max()
                if self.historyReps[0].deviationCm == nil, let dev = computedDev {
                    self.historyReps[0].deviationCm = dev
                    self.currentDeviationCm = dev
                }
                if let setIdx = self.setReps.lastIndex(where: { $0.id == first.id }) {
                    self.setReps[setIdx].trajectoryPoints = points
                    if self.setReps[setIdx].deviationCm == nil, let dev = computedDev {
                        self.setReps[setIdx].deviationCm = dev
                    }
                }
                self.pendingTrajectory = nil
                self.pendingTrajectoryDate = nil
            } else {
                self.pendingTrajectory = points
                self.pendingTrajectoryDate = now
            }
        }
    }
}

extension BluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            // Ready to scan
        } else {
            DispatchQueue.main.async {
                self.resetConnectionState()
            }
        }
    }
    
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        centralManager.stopScan()
        if let active = self.peripheral,
           active.identifier != peripheral.identifier,
           (active.state == .connecting || active.state == .connected) {
            return
        }
        self.peripheral = peripheral
        self.peripheral?.delegate = self
        centralManager.connect(peripheral, options: nil)
    }
    
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        DispatchQueue.main.async {
            self.dataCharacteristic = nil
            self.cmdCharacteristic = nil
            self.pathCharacteristic = nil
            self.pendingTrajectory = nil
            self.pendingTrajectoryDate = nil
            self.isConnected = true
        }
        peripheral.discoverServices([serviceUUID])
    }
    
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if let error = error {
            print("[VBT] Failed to connect: \(error.localizedDescription)")
        }
        DispatchQueue.main.async {
            self.resetConnectionState()
        }
    }
    
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if let error = error {
            print("[VBT] Disconnected with error: \(error.localizedDescription)")
        }
        DispatchQueue.main.async {
            self.resetConnectionState()
        }
    }
}

extension BluetoothManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            print("[VBT] Service discovery error: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else { return }
        for service in services where service.uuid == serviceUUID {
            peripheral.discoverCharacteristics([dataCharUUID, cmdCharUUID, pathCharUUID], for: service)
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            print("[VBT] Characteristic discovery error: \(error.localizedDescription)")
            return
        }
        guard let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            if characteristic.uuid == dataCharUUID {
                self.dataCharacteristic = characteristic
                if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            } else if characteristic.uuid == cmdCharUUID {
                self.cmdCharacteristic = characteristic
                DispatchQueue.main.async {
                    self.sendLiftCommand(liftName: self.currentLift)
                }
            } else if characteristic.uuid == pathCharUUID {
                self.pathCharacteristic = characteristic
                if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            }
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            print("[VBT] Notification state error for \(characteristic.uuid.uuidString): \(error.localizedDescription)")
            return
        }
        if characteristic.isNotifying {
            let maxWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
            print("[VBT] Subscribed to \(characteristic.uuid.uuidString) (max write: \(maxWrite) B)")
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            print("[VBT] Characteristic update error for \(characteristic.uuid.uuidString): \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value,
              !data.isEmpty,
              let stringValue = String(data: data, encoding: .utf8) else { return }
        if characteristic.uuid == dataCharUUID {
            handleIncomingData(stringValue)
        } else if characteristic.uuid == pathCharUUID {
            handleIncomingPathData(stringValue)
        }
    }
}
