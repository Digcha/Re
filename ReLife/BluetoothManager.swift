import CoreBluetooth
import Foundation
import SwiftUI

final class BluetoothManager: NSObject, ObservableObject {
    static let shared = BluetoothManager()

    @Published private(set) var isConnected = false
    @Published private(set) var isScanning = false
    @Published private(set) var isConnecting = false
    @Published var lastError: String?
    @Published var didSkipConnection: Bool = false
    @Published var receivedValue: Int = 0
    @Published private(set) var syncStatusText: String = "Nicht synchronisiert"
    @Published private(set) var syncProgress: Double?

    private struct PendingCommand {
        let data: Data
        let description: String
    }

    private var centralManager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var dataCharacteristic: CBCharacteristic?
    private var controlCharacteristic: CBCharacteristic?
    private var statusCharacteristic: CBCharacteristic?
    private let centralQueue = DispatchQueue(label: "relife.bluetooth.central", qos: .userInitiated)
    private weak var sampleStore: SampleStore?

    private var pendingCommands: [PendingCommand] = []
    private var isAwaitingWriteResponse = false

    private var dataNotifyEnabled = false
    private var statusNotifyEnabled = false
    private var didKickOffHandshake = false
    private var didRequestSyncForConnection = false
    private var lastKnownStatus: ReLifeStatusPacket?

    private var bufferedRecords: [UInt32: ReLifeSample] = [:]
    private var isPersistingBufferedRecords = false
    private var pendingAckUpToID: UInt32?
    private var lastResumeRecordID: UInt32 = 0
    private var refreshContinuation: CheckedContinuation<Void, Never>?

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: centralQueue, options: [
            CBCentralManagerOptionShowPowerAlertKey: true
        ])
    }

    func configure(sampleStore: SampleStore) {
        self.sampleStore = sampleStore
    }

    func startScan() {
        guard centralManager.state == .poweredOn else {
            debug("Scan aborted – Bluetooth state \(centralManager.state.rawValue)")
            return
        }
        guard !isScanning, peripheral == nil, !isConnecting else { return }

        DispatchQueue.main.async {
            self.lastError = nil
            self.isScanning = true
            self.syncStatusText = "Suche nach ReLife M1"
        }

        centralManager.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
    }

    func stopScan() {
        guard isScanning else { return }
        centralManager.stopScan()
        DispatchQueue.main.async {
            self.isScanning = false
        }
    }

    func skipToDashboard() {
        stopScan()
        DispatchQueue.main.async {
            self.didSkipConnection = true
            self.lastError = nil
            self.isConnected = false
            self.isConnecting = false
            self.syncProgress = nil
            self.syncStatusText = "Verbindung übersprungen"
        }
        clearPeripheralState()
    }

    func resetAfterDataClear() {
        centralQueue.async { [weak self] in
            guard let self else { return }
            if let peripheral {
                centralManager.cancelPeripheralConnection(peripheral)
            }
            clearPeripheralState()
            DispatchQueue.main.async {
                self.didSkipConnection = false
                self.lastError = nil
                self.isConnected = false
                self.isConnecting = false
                self.isScanning = false
                self.syncStatusText = "Daten gelöscht"
                self.syncProgress = nil
            }
            startScan()
        }
    }

    func resumeConnectionFlow() {
        centralQueue.async { [weak self] in
            guard let self else { return }
            clearPeripheralState()
            DispatchQueue.main.async {
                self.didSkipConnection = false
                self.lastError = nil
                self.isConnected = false
                self.syncStatusText = "Bereit zum Verbinden"
                self.syncProgress = nil
            }
            startScan()
        }
    }

    func appDidBecomeActive() {
        centralQueue.async { [weak self] in
            guard let self else { return }
            guard peripheral != nil, controlCharacteristic != nil, dataNotifyEnabled, statusNotifyEnabled else {
                return
            }
            didKickOffHandshake = false
            didRequestSyncForConnection = false
            beginHandshakeIfPossible(reason: "App aktiv")
        }
    }

    func forceSync() async {
        await withCheckedContinuation { continuation in
            centralQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }

                self.refreshContinuation?.resume()
                self.refreshContinuation = continuation
                self.forceSyncLocked()
            }
        }
    }

    private func clearPeripheralState() {
        peripheral = nil
        dataCharacteristic = nil
        controlCharacteristic = nil
        statusCharacteristic = nil
        dataNotifyEnabled = false
        statusNotifyEnabled = false
        didKickOffHandshake = false
        didRequestSyncForConnection = false
        lastKnownStatus = nil
        isPersistingBufferedRecords = false
        bufferedRecords.removeAll(keepingCapacity: false)
        pendingCommands.removeAll(keepingCapacity: false)
        pendingAckUpToID = nil
        lastResumeRecordID = 0
        isAwaitingWriteResponse = false
        finishRefreshRequest()
    }

    private func updateSyncStatus(_ text: String, progress: Double? = nil) {
        DispatchQueue.main.async {
            self.syncStatusText = text
            self.syncProgress = progress
        }
    }

    private func enqueueCommand(_ data: Data, description: String) {
        pendingCommands.append(PendingCommand(data: data, description: description))
        processNextCommandIfPossible()
    }

    private func processNextCommandIfPossible() {
        guard !isAwaitingWriteResponse,
              let peripheral,
              let controlCharacteristic,
              !pendingCommands.isEmpty else {
            return
        }

        let next = pendingCommands.removeFirst()
        let writeType: CBCharacteristicWriteType = controlCharacteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        if writeType == .withResponse {
            isAwaitingWriteResponse = true
        }

        debug("BLE -> \(next.description)")
        peripheral.writeValue(next.data, for: controlCharacteristic, type: writeType)

        if writeType == .withoutResponse {
            processNextCommandIfPossible()
        }
    }

    private func beginHandshakeIfPossible(reason: String) {
        guard peripheral != nil,
              controlCharacteristic != nil,
              dataNotifyEnabled,
              statusNotifyEnabled,
              !didKickOffHandshake else {
            return
        }

        didKickOffHandshake = true
        sampleStore?.prepareForSync()
        updateSyncStatus("Uhr synchronisieren")
        enqueueCommand(ReLifeBLEProfile.rtcSyncCommand(), description: "RTC_SYNC")
        enqueueCommand(ReLifeBLEProfile.command(.getStatus), description: "GET_STATUS")
        if let statusCharacteristic {
            peripheral?.readValue(for: statusCharacteristic)
        }
        debug("Handshake queued (\(reason))")
    }

    private func forceSyncLocked() {
        guard centralManager.state == .poweredOn else {
            updateSyncStatus("Bluetooth ist nicht aktiv")
            finishRefreshRequest()
            return
        }

        guard peripheral != nil else {
            updateSyncStatus("Suche nach ReLife M1")
            startScan()
            finishRefreshRequest()
            return
        }

        guard controlCharacteristic != nil else {
            updateSyncStatus("Verbindung wird vorbereitet")
            finishRefreshRequest()
            return
        }

        guard dataNotifyEnabled else {
            updateSyncStatus("Datenkanal noch nicht aktiv")
            finishRefreshRequest()
            return
        }

        guard statusNotifyEnabled else {
            updateSyncStatus("Statuskanal noch nicht aktiv")
            finishRefreshRequest()
            return
        }

        if let status = lastKnownStatus, status.state == .syncing || status.state == .waitingAck {
            updateSyncStatus("Sync läuft bereits", progress: progressFor(status: status))
            if status.state == .waitingAck {
                handleWaitingAckStatus(status)
            }
            return
        }

        didKickOffHandshake = false
        didRequestSyncForConnection = false
        updateSyncStatus("Sync wird manuell gestartet")
        beginHandshakeIfPossible(reason: "Manueller Sync")
    }

    private func startSyncIfPossible(from status: ReLifeStatusPacket) {
        guard !didRequestSyncForConnection else {
            return
        }

        sampleStore?.markConfirmed(upTo: status.lastConfirmedID)

        if status.state == .waitingAck {
            handleWaitingAckStatus(status)
            return
        }

        if status.errorCode == .rtc {
            updateSyncStatus("Zeit wird an das Board gesendet")
            enqueueCommand(ReLifeBLEProfile.rtcSyncCommand(), description: "RTC_SYNC (retry)")
            enqueueCommand(ReLifeBLEProfile.command(.getStatus), description: "GET_STATUS (retry)")
            return
        }

        let localConfirmed = sampleStore?.lastConfirmedRecordID ?? 0
        let resumeID = min(localConfirmed, status.lastConfirmedID)
        lastResumeRecordID = resumeID
        bufferedRecords.removeAll(keepingCapacity: true)
        pendingAckUpToID = nil

        guard status.newestRecordID > resumeID else {
            sampleStore?.finishLoading()
            updateSyncStatus("Keine neuen Daten", progress: nil)
            return
        }

        didRequestSyncForConnection = true
        updateSyncStatus("Synchronisiere Records ab ID \(resumeID + 1)", progress: 0)
        enqueueCommand(ReLifeBLEProfile.command(.startSync, value: resumeID), description: "START_SYNC \(resumeID)")
    }

    private func handleWaitingAckStatus(_ status: ReLifeStatusPacket) {
        sampleStore?.markConfirmed(upTo: status.lastConfirmedID)

        if let pendingAckUpToID, status.lastConfirmedID >= pendingAckUpToID {
            completeSync(with: status, summaryText: "Sync bestätigt bis ID \(pendingAckUpToID)")
            return
        }

        if isPersistingBufferedRecords {
            updateSyncStatus("Speichere empfangene Records lokal")
            return
        }

        if !bufferedRecords.isEmpty {
            persistBufferedRecordsAndAcknowledge(status: status)
            return
        }

        let ackable = sampleStore?.highestContiguousStoredRecordID(
            startingAfter: status.lastConfirmedID,
            upTo: status.snapshotEndID
        ) ?? status.lastConfirmedID

        if ackable > status.lastConfirmedID {
            pendingAckUpToID = ackable
            updateSyncStatus("Bestätige gespeicherte Records bis ID \(ackable)", progress: 1)
            enqueueCommand(ReLifeBLEProfile.command(.ackUpTo, value: ackable), description: "ACK_UP_TO \(ackable)")
        } else {
            updateSyncStatus("Board wartet auf Bestätigung, starte Sync neu")
            didRequestSyncForConnection = false
            enqueueCommand(ReLifeBLEProfile.command(.abortSync), description: "ABORT_SYNC")
            enqueueCommand(ReLifeBLEProfile.command(.getStatus), description: "GET_STATUS after abort")
        }
    }

    private func persistBufferedRecordsAndAcknowledge(status: ReLifeStatusPacket) {
        guard !isPersistingBufferedRecords else {
            return
        }

        let records = bufferedRecords.values.sorted { lhs, rhs in
            (lhs.recordID ?? 0) < (rhs.recordID ?? 0)
        }
        let ackID = highestContiguousBufferedID(startingAfter: status.lastConfirmedID, upTo: status.snapshotEndID)

        guard ackID > status.lastConfirmedID else {
            updateSyncStatus("Lücke im Datenstrom erkannt, Sync wird neu gestartet")
            didRequestSyncForConnection = false
            enqueueCommand(ReLifeBLEProfile.command(.abortSync), description: "ABORT_SYNC (gap)")
            enqueueCommand(ReLifeBLEProfile.command(.getStatus), description: "GET_STATUS after gap")
            return
        }

        guard let sampleStore else {
            return
        }

        isPersistingBufferedRecords = true
        updateSyncStatus("Speichere \(records.count) Records lokal", progress: progressFor(status: status))

        sampleStore.importSamples(records, transferBytes: records.count * ReLifeBLEProfile.recordWireLength) { [weak self] summary in
            guard let self else { return }
            self.centralQueue.async {
                self.isPersistingBufferedRecords = false
                self.pendingAckUpToID = ackID
                self.updateSyncStatus("Bestätige bis ID \(ackID)", progress: 1)
                self.debugImportSummary(summary)
                self.enqueueCommand(ReLifeBLEProfile.command(.ackUpTo, value: ackID), description: "ACK_UP_TO \(ackID)")
                self.bufferedRecords.removeAll(keepingCapacity: true)
            }
        }
    }

    private func debugImportSummary(_ summary: SampleImportSummary) {
        debug("Imported \(summary.inserted) new, \(summary.updated) updated, total \(summary.total), highest stored \(summary.highestStoredRecordID ?? 0)")
    }

    private func completeSync(with status: ReLifeStatusPacket, summaryText: String) {
        sampleStore?.markConfirmed(upTo: status.lastConfirmedID)
        sampleStore?.finishLoading()
        bufferedRecords.removeAll(keepingCapacity: true)
        isPersistingBufferedRecords = false
        pendingAckUpToID = nil
        didRequestSyncForConnection = true
        updateSyncStatus(summaryText, progress: nil)
        finishRefreshRequest()
    }

    private func finishRefreshRequest() {
        refreshContinuation?.resume()
        refreshContinuation = nil
    }

    private func highestContiguousBufferedID(startingAfter startRecordID: UInt32, upTo upperBound: UInt32) -> UInt32 {
        guard upperBound > startRecordID else {
            return startRecordID
        }

        var nextExpected = startRecordID + 1
        while nextExpected <= upperBound {
            guard bufferedRecords[nextExpected] != nil else {
                return nextExpected - 1
            }
            nextExpected += 1
        }
        return upperBound
    }

    private func progressFor(status: ReLifeStatusPacket) -> Double? {
        guard status.snapshotEndID > lastResumeRecordID else {
            return nil
        }

        let expectedCount = Double(status.snapshotEndID - lastResumeRecordID)
        guard expectedCount > 0 else {
            return nil
        }

        let receivedCount = Double(bufferedRecords.count)
        return min(receivedCount / expectedCount, 1.0)
    }

    private func handleStatusPacket(_ status: ReLifeStatusPacket) {
        lastKnownStatus = status
        sampleStore?.markConfirmed(upTo: status.lastConfirmedID)

        switch status.state {
        case .idle:
            if let pendingAckUpToID, status.lastConfirmedID >= pendingAckUpToID {
                completeSync(with: status, summaryText: "Sync fertig: bestätigt bis ID \(pendingAckUpToID)")
            } else if status.newestRecordID <= min(sampleStore?.lastConfirmedRecordID ?? 0, status.lastConfirmedID) {
                sampleStore?.finishLoading()
                updateSyncStatus("Keine neuen Daten", progress: nil)
                finishRefreshRequest()
            } else {
                updateSyncStatus("Board bereit", progress: nil)
                startSyncIfPossible(from: status)
            }

        case .syncing:
            updateSyncStatus("Empfange Daten vom Board", progress: progressFor(status: status))

        case .waitingAck:
            handleWaitingAckStatus(status)

        case .error:
            switch status.errorCode {
            case .rtc:
                updateSyncStatus("Board braucht Zeit vom iPhone")
                didRequestSyncForConnection = false
                enqueueCommand(ReLifeBLEProfile.rtcSyncCommand(), description: "RTC_SYNC (error recovery)")
                enqueueCommand(ReLifeBLEProfile.command(.getStatus), description: "GET_STATUS (error recovery)")
            case .storage:
                sampleStore?.finishLoading()
                updateSyncStatus("Speicherfehler auf dem Board")
                finishRefreshRequest()
            case .sync:
                sampleStore?.finishLoading()
                updateSyncStatus("Sync fehlgeschlagen, Status wird neu geholt")
                didRequestSyncForConnection = false
                enqueueCommand(ReLifeBLEProfile.command(.getStatus), description: "GET_STATUS (sync error)")
            case .protocolError:
                sampleStore?.finishLoading()
                updateSyncStatus("Protokollfehler zwischen App und Board")
                finishRefreshRequest()
            case .fram:
                sampleStore?.finishLoading()
                updateSyncStatus("FRAM-Fehler auf dem Board")
                finishRefreshRequest()
            case .sensor:
                sampleStore?.finishLoading()
                updateSyncStatus("Sensorfehler auf dem Board")
                finishRefreshRequest()
            case .none:
                sampleStore?.finishLoading()
                updateSyncStatus("Unbekannter Board-Fehler")
                finishRefreshRequest()
            }
        }
    }

    private func handleIncomingRecord(_ sample: ReLifeSample) {
        guard let recordID = sample.recordID else {
            return
        }

        if let existing = bufferedRecords[recordID] {
            bufferedRecords[recordID] = existing.merged(with: sample)
        } else {
            bufferedRecords[recordID] = sample
        }

        if sample.hasHeartRate {
            DispatchQueue.main.async {
                self.receivedValue = Int(sample.hr)
            }
        }

        if let status = lastKnownStatus {
            updateSyncStatus("Empfange Daten vom Board", progress: progressFor(status: status))
        } else {
            updateSyncStatus("Empfange Daten vom Board")
        }
    }
}

extension BluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            startScan()
        case .poweredOff:
            stopScan()
            clearPeripheralState()
            DispatchQueue.main.async {
                self.isConnected = false
                self.lastError = "Bluetooth ist deaktiviert"
                self.syncStatusText = "Bluetooth aus"
                self.syncProgress = nil
            }
        default:
            DispatchQueue.main.async {
                self.syncStatusText = "Bluetooth Status \(central.state.rawValue)"
            }
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard ReLifeBLEProfile.advertisementMatches(advertisementData, peripheralName: peripheral.name) else {
            return
        }
        guard self.peripheral == nil, !isConnecting else { return }

        stopScan()
        DispatchQueue.main.async {
            self.isConnecting = true
            self.syncStatusText = "Verbinde mit \(peripheral.name ?? ReLifeBLEProfile.deviceName)"
        }

        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        debug("Connected to \(peripheral.name ?? ReLifeBLEProfile.deviceName)")
        DispatchQueue.main.async {
            self.didSkipConnection = false
            self.isScanning = false
            self.isConnected = true
            self.isConnecting = false
            self.lastError = nil
            self.syncStatusText = "Verbunden, suche Service"
        }
        peripheral.discoverServices([ReLifeBLEProfile.serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let message = error?.localizedDescription ?? "Unbekannter Fehler"
        DispatchQueue.main.async {
            self.lastError = message
            self.isConnected = false
            self.isConnecting = false
            self.syncStatusText = "Verbindung fehlgeschlagen"
        }
        clearPeripheralState()
        startScan()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let message = error?.localizedDescription
        clearPeripheralState()
        sampleStore?.finishLoading()
        DispatchQueue.main.async {
            self.isConnected = false
            self.isConnecting = false
            self.lastError = message
            self.syncStatusText = message == nil ? "Verbindung getrennt" : "Verbindung unterbrochen"
            self.syncProgress = nil
        }
        startScan()
    }
}

extension BluetoothManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            DispatchQueue.main.async {
                self.lastError = error.localizedDescription
                self.syncStatusText = "Service-Suche fehlgeschlagen"
            }
            return
        }

        guard let services = peripheral.services else {
            return
        }

        for service in services where service.uuid == ReLifeBLEProfile.serviceUUID {
            peripheral.discoverCharacteristics(
                [ReLifeBLEProfile.dataUUID, ReLifeBLEProfile.controlUUID, ReLifeBLEProfile.statusUUID],
                for: service
            )
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            DispatchQueue.main.async {
                self.lastError = error.localizedDescription
                self.syncStatusText = "Characteristic-Suche fehlgeschlagen"
            }
            return
        }

        guard let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            switch characteristic.uuid {
            case ReLifeBLEProfile.dataUUID:
                dataCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
            case ReLifeBLEProfile.controlUUID:
                controlCharacteristic = characteristic
            case ReLifeBLEProfile.statusUUID:
                statusCharacteristic = characteristic
                peripheral.setNotifyValue(true, for: characteristic)
                peripheral.readValue(for: characteristic)
            default:
                break
            }
        }

        beginHandshakeIfPossible(reason: "Characteristics discovered")
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            DispatchQueue.main.async {
                self.lastError = error.localizedDescription
                self.syncStatusText = "Notify-Aktivierung fehlgeschlagen"
            }
            return
        }

        switch characteristic.uuid {
        case ReLifeBLEProfile.dataUUID:
            dataNotifyEnabled = characteristic.isNotifying
        case ReLifeBLEProfile.statusUUID:
            statusNotifyEnabled = characteristic.isNotifying
        default:
            break
        }

        if dataNotifyEnabled && statusNotifyEnabled {
            updateSyncStatus("Benachrichtigungen aktiv")
        }

        beginHandshakeIfPossible(reason: "Notify active")
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == ReLifeBLEProfile.controlUUID else {
            return
        }

        isAwaitingWriteResponse = false

        if let error {
            DispatchQueue.main.async {
                self.lastError = error.localizedDescription
                self.syncStatusText = "Senden an das Board fehlgeschlagen"
            }
        }

        processNextCommandIfPossible()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            DispatchQueue.main.async {
                self.lastError = error.localizedDescription
            }
            return
        }

        guard let data = characteristic.value, !data.isEmpty else {
            return
        }

        switch characteristic.uuid {
        case ReLifeBLEProfile.statusUUID:
            guard let status = ReLifeBLEProfile.parseStatus(data) else {
                DispatchQueue.main.async {
                    self.lastError = "Statuspaket konnte nicht gelesen werden"
                }
                return
            }
            handleStatusPacket(status)

        case ReLifeBLEProfile.dataUUID:
            guard let sample = ReLifeBLEProfile.parseRecord(data) else {
                DispatchQueue.main.async {
                    self.lastError = "Beschädigtes Datenpaket empfangen"
                }
                return
            }
            handleIncomingRecord(sample)

        default:
            break
        }
    }
}
