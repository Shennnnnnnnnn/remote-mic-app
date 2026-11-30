import AppleRemotePacketLogger
import CoreBluetooth
import CryptoKit
import Foundation
import IOKit.hid

/// Physical buttons on the JMGO Controller (VID 0x0508, PID 0x0111).
///
/// Verified on real hardware (2026-11-28): all 13 physical buttons arrive over
/// standard macOS `IOHIDManager` on Consumer Control Report ID `0x02` (Usage Page `0x0C`).
enum JMGORemoteControl: String, CaseIterable, Equatable, Hashable {
    case power
    case voice
    case up
    case down
    case left
    case right
    case ok
    case back
    case home
    case apps
    case volumeUp = "volume_up"
    case volumeDown = "volume_down"
    case menu

    /// Corresponding host `RemoteButton`, or `nil` for the dedicated voice key.
    var remoteButton: RemoteButton? {
        switch self {
        case .power: return .power
        case .voice: return nil
        case .up: return .up
        case .down: return .down
        case .left: return .left
        case .right: return .right
        case .ok: return .ok
        case .back: return .back
        case .home: return .home
        case .apps: return .apps
        case .volumeUp: return .volumeUp
        case .volumeDown: return .volumeDown
        case .menu: return .menu
        }
    }

    var consumerUsage: UInt16 {
        switch self {
        case .power: return 0x00C4
        case .voice: return 0x00C0
        case .up: return 0x0042
        case .down: return 0x0043
        case .left: return 0x0044
        case .right: return 0x0045
        case .ok: return 0x0084
        case .back: return 0x0224
        case .home: return 0x00C3
        case .apps: return 0x00C2
        case .volumeUp: return 0x00E9
        case .volumeDown: return 0x00EA
        case .menu: return 0x0040
        }
    }

    /// Native system events that may still leak if `UserKeyMapping` cannot neutralize them.
    var nativeEvents: Set<RemoteNativeEvent> {
        switch self {
        case .volumeUp: return [.systemKey(type: 0)]
        case .volumeDown: return [.systemKey(type: 1)]
        default: return []
        }
    }

    static let usageMap: [UInt16: JMGORemoteControl] = Dictionary(
        uniqueKeysWithValues: allCases.map { ($0.consumerUsage, $0) }
    )

    static func identify(consumerUsage: UInt16) -> JMGORemoteControl? {
        usageMap[consumerUsage]
    }

    /// Parse a JMGO HID Consumer Control input report (Report ID `0x02`, 6 bytes:
    /// `[0x02, lo1, hi1, lo2, hi2, 0x00]`) into the set of currently pressed controls.
    static func parseConsumerReport(reportID: UInt32, bytes: [UInt8]) -> Set<JMGORemoteControl>? {
        guard reportID == 0x02 else { return nil }
        let payloadStart: Int
        if bytes.count >= 6, bytes[0] == 0x02 {
            payloadStart = 1
        } else if bytes.count >= 4 {
            payloadStart = 0
        } else {
            return nil
        }

        var controls = Set<JMGORemoteControl>()
        var offset = payloadStart
        let limit = min(bytes.count, payloadStart + 4)
        while offset + 1 < limit {
            let usage = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
            if usage != 0, let control = identify(consumerUsage: usage) {
                controls.insert(control)
            }
            offset += 2
        }
        return controls
    }
}

struct JMGORemoteDeviceMatch: Equatable {
    static let vendorID = 0x0508
    static let productID = 0x0111
    static let acceptedPrimaryUsagePages: Set<Int> = [0x01, 0x0C]
    /// Consumer usages that must be neutralized via `UserKeyMapping` when custom mapping is active.
    static let nativeSuppressionMappings: [HIDUsageMapping] = [
        HIDUsageMapping(source: 0x0000_000C_0000_00E9, destination: 0),
        HIDUsageMapping(source: 0x0000_000C_0000_00EA, destination: 0),
    ]

    static func accepts(vendorID: Int?, productID: Int?, primaryUsagePage: Int?) -> Bool {
        vendorID == Self.vendorID
            && productID == Self.productID
            && primaryUsagePage.map(acceptedPrimaryUsagePages.contains) == true
    }

    /// Stable, privacy-preserving device fingerprint (never exposes raw MAC/serial/UUID).
    static func fingerprint(
        serialNumber: String?,
        physicalUniqueID: String?,
        locationID: Int?
    ) -> String {
        let raw: String
        if let physicalUniqueID = physicalUniqueID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !physicalUniqueID.isEmpty {
            raw = "jmgo:phys:\(physicalUniqueID.lowercased())"
        } else if let serial = serialNumber?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !serial.isEmpty {
            raw = "jmgo:serial:\(serial.lowercased())"
        } else if let locationID, locationID != 0 {
            raw = "jmgo:loc:\(locationID)"
        } else {
            raw = "jmgo:default:0508:0111"
        }
        let digest = SHA256.hash(data: Data(raw.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "jmgo-\(hex)"
    }
}

struct JMGORemoteControlEvent: Equatable {
    enum Phase: String, Equatable {
        case began
        case ended
        case cancelled
    }

    let device: RemoteHardwareDeviceIdentity
    let control: JMGORemoteControl
    let phase: Phase
    let timestampUptime: TimeInterval
    let cancellationReason: String?
}

struct JMGORemoteConnection: Equatable {
    let device: RemoteHardwareDeviceIdentity
    let fingerprint: String
    let systemName: String?
    let isConnected: Bool
}

/// Pure-state transition tracker for JMGO HID reports.
///
/// Handles duplicate press frames, duplicate release frames (JMGO voice release sends
/// two `[02 00 00 00 00 00]` reports ~130 ms apart), simultaneous keys, and cancellation
/// on disconnect/stop/permission revoke.
struct JMGOControlEdgeTracker {
    private(set) var pressedByDevice: [RemoteHardwareDeviceIdentity: Set<JMGORemoteControl>] = [:]

    mutating func consume(
        controls: Set<JMGORemoteControl>,
        for device: RemoteHardwareDeviceIdentity,
        timestampUptime: TimeInterval
    ) -> [JMGORemoteControlEvent] {
        let previous = pressedByDevice[device] ?? []
        guard previous != controls else { return [] }

        var events: [JMGORemoteControlEvent] = []
        let released = previous.subtracting(controls)
        let pressed = controls.subtracting(previous)

        for control in JMGORemoteControl.allCases where released.contains(control) {
            events.append(JMGORemoteControlEvent(
                device: device,
                control: control,
                phase: .ended,
                timestampUptime: timestampUptime,
                cancellationReason: nil
            ))
        }
        for control in JMGORemoteControl.allCases where pressed.contains(control) {
            events.append(JMGORemoteControlEvent(
                device: device,
                control: control,
                phase: .began,
                timestampUptime: timestampUptime,
                cancellationReason: nil
            ))
        }

        if controls.isEmpty {
            pressedByDevice.removeValue(forKey: device)
        } else {
            pressedByDevice[device] = controls
        }
        return events
    }

    mutating func cancel(
        device: RemoteHardwareDeviceIdentity,
        reason: String,
        timestampUptime: TimeInterval
    ) -> [JMGORemoteControlEvent] {
        guard let active = pressedByDevice.removeValue(forKey: device), !active.isEmpty else {
            return []
        }
        return JMGORemoteControl.allCases.filter { active.contains($0) }.map { control in
            JMGORemoteControlEvent(
                device: device,
                control: control,
                phase: .cancelled,
                timestampUptime: timestampUptime,
                cancellationReason: reason
            )
        }
    }

    mutating func cancelAll(
        reason: String,
        timestampUptime: TimeInterval
    ) -> [JMGORemoteControlEvent] {
        let devices = Array(pressedByDevice.keys)
        return devices.flatMap {
            cancel(device: $0, reason: reason, timestampUptime: timestampUptime)
        }
    }
}

/// Parses JMGO BLE `1920/2B00` voice control notifications without exposing host MAC bytes.
enum JMGOBLEVoiceControlSignal: Equatable {
    case voiceStart
    case voiceStop

    static func parse(_ data: Data) -> Self? {
        guard data.count >= 3, data[data.startIndex] == 0x07, data[data.startIndex + 1] == 0xFC else {
            return nil
        }
        switch data[data.startIndex + 2] {
        case 0x06: return .voiceStart
        case 0x07: return .voiceStop
        default: return nil
        }
    }
}

private func jmgoDeviceMatched(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    device: IOHIDDevice
) {
    guard let context else { return }
    Unmanaged<JMGORemoteHIDAdapter>.fromOpaque(context)
        .takeUnretainedValue()
        .deviceDidMatch(result: result, device: device)
}

private func jmgoDeviceRemoved(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    device: IOHIDDevice
) {
    guard let context else { return }
    Unmanaged<JMGORemoteHIDAdapter>.fromOpaque(context)
        .takeUnretainedValue()
        .deviceDidRemove(device)
}

private func jmgoInputReportCallback(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    type: IOHIDReportType,
    reportID: UInt32,
    report: UnsafeMutablePointer<UInt8>,
    reportLength: CFIndex
) {
    guard result == kIOReturnSuccess, type == kIOHIDReportTypeInput,
          reportLength > 0, let context, let sender else { return }
    let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
    let bytes = Array(UnsafeBufferPointer(start: report, count: reportLength))
    Unmanaged<JMGORemoteHIDAdapter>.fromOpaque(context)
        .takeUnretainedValue()
        .handleInputReport(device: device, reportID: reportID, bytes: bytes)
}

/// macOS `IOHIDManager` adapter for JMGO Controller (VID `0x0508`, PID `0x0111`).
final class JMGORemoteHIDAdapter {
    static let descriptor = RemoteHardwareDescriptor(
        adapterID: "jmgo_remote",
        modelID: "jmgo-controller",
        capabilities: [.controlEdges, .voiceStream, .batteryLevel]
    )

    private final class AttachedInterface {
        let device: IOHIDDevice
        let identity: RemoteHardwareDeviceIdentity
        let fingerprint: String
        let systemName: String?
        let reportBuffer: UnsafeMutablePointer<UInt8>
        let reportBufferLength = 512

        init(
            device: IOHIDDevice,
            identity: RemoteHardwareDeviceIdentity,
            fingerprint: String,
            systemName: String?
        ) {
            self.device = device
            self.identity = identity
            self.fingerprint = fingerprint
            self.systemName = systemName
            reportBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: reportBufferLength)
            reportBuffer.initialize(repeating: 0, count: reportBufferLength)
        }

        deinit {
            reportBuffer.deinitialize(count: reportBufferLength)
            reportBuffer.deallocate()
        }
    }

    var onConnection: ((JMGORemoteConnection) -> Void)?
    var onControlEvent: ((JMGORemoteControlEvent) -> Void)?

    private let inputMonitoringGranted: () -> Bool
    private let permissionStatusProbe: PermissionStatusProbe
    private let logger: (String) -> Void
    private var manager: IOHIDManager?
    private var interfaces: [UInt: AttachedInterface] = [:]
    private var interfaceCountByIdentity: [RemoteHardwareDeviceIdentity: Int] = [:]
    private var fingerprintByIdentity: [RemoteHardwareDeviceIdentity: String] = [:]
    private var systemNameByIdentity: [RemoteHardwareDeviceIdentity: String] = [:]
    private var edgeTracker = JMGOControlEdgeTracker()
    private var permissionTimer: DispatchSourceTimer?
    private var permissionMonitorGeneration = UUID()
    private var isPermissionQueryPending = false
    private var isStarted = false

    init(
        inputMonitoringGranted: @escaping () -> Bool = { HIDRemoteMonitor.isInputMonitoringGranted },
        permissionStatusProbe: PermissionStatusProbe = .shared,
        logger: @escaping (String) -> Void = AppLogger.shared.write
    ) {
        self.inputMonitoringGranted = inputMonitoringGranted
        self.permissionStatusProbe = permissionStatusProbe
        self.logger = logger
    }

    deinit {
        stop(reason: "deinit")
    }

    var isAnyDeviceConnected: Bool {
        !interfaceCountByIdentity.isEmpty
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        if !inputMonitoringGranted() {
            logger("JMGO HID phase=waiting reason=input_monitoring_required")
            startPermissionMonitor()
            return
        }
        openManager()
    }

    func stop(reason: String = "stopped") {
        isStarted = false
        stopPermissionMonitor()
        let cancelled = edgeTracker.cancelAll(
            reason: reason,
            timestampUptime: ProcessInfo.processInfo.systemUptime
        )
        for event in cancelled {
            onControlEvent?(event)
        }
        let connectedIdentities = Array(interfaceCountByIdentity.keys)
        tearDownManager()
        for identity in connectedIdentities {
            let fingerprint = fingerprintByIdentity.removeValue(forKey: identity) ?? identity.instanceID
            let systemName = systemNameByIdentity.removeValue(forKey: identity)
            onConnection?(JMGORemoteConnection(
                device: identity,
                fingerprint: fingerprint,
                systemName: systemName,
                isConnected: false
            ))
        }
        interfaceCountByIdentity.removeAll()
        logger("JMGO HID phase=stopped reason=\(reason)")
    }

    private func openManager() {
        guard manager == nil else { return }
        let hidManager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Any]] = [
            [
                kIOHIDVendorIDKey as String: JMGORemoteDeviceMatch.vendorID,
                kIOHIDProductIDKey as String: JMGORemoteDeviceMatch.productID,
            ],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(hidManager, matching as CFArray)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(hidManager, jmgoDeviceMatched, context)
        IOHIDManagerRegisterDeviceRemovalCallback(hidManager, jmgoDeviceRemoved, context)
        IOHIDManagerScheduleWithRunLoop(hidManager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let openStatus = IOHIDManagerOpen(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openStatus == kIOReturnSuccess else {
            IOHIDManagerUnscheduleFromRunLoop(hidManager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            logger("JMGO HID phase=failed reason=manager_open_error status=\(openStatus)")
            startPermissionMonitor()
            return
        }
        manager = hidManager
        stopPermissionMonitor()
        logger("JMGO HID phase=started result=listening")
    }

    private func tearDownManager() {
        for interface in interfaces.values {
            IOHIDDeviceRegisterInputReportCallback(
                interface.device,
                interface.reportBuffer,
                interface.reportBufferLength,
                nil,
                nil
            )
            IOHIDDeviceClose(interface.device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        interfaces.removeAll()
        if let manager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            self.manager = nil
        }
    }

    private func startPermissionMonitor() {
        guard permissionTimer == nil else { return }
        let generation = UUID()
        permissionMonitorGeneration = generation
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.5)
        timer.setEventHandler { [weak self] in
            guard let self, self.isStarted, self.permissionMonitorGeneration == generation else { return }
            guard !self.isPermissionQueryPending else { return }
            self.isPermissionQueryPending = true
            self.permissionStatusProbe.fetch { [weak self] snapshot in
                guard let self else { return }
                self.isPermissionQueryPending = false
                guard self.isStarted, self.permissionMonitorGeneration == generation else { return }
                if snapshot.inputMonitoring || self.inputMonitoringGranted() {
                    self.openManager()
                }
            }
        }
        permissionTimer = timer
        timer.resume()
    }

    private func stopPermissionMonitor() {
        permissionTimer?.cancel()
        permissionTimer = nil
        permissionMonitorGeneration = UUID()
        isPermissionQueryPending = false
    }

    fileprivate func deviceDidMatch(result: IOReturn, device: IOHIDDevice) {
        guard result == kIOReturnSuccess else { return }
        let vendorID = intProperty(device, key: kIOHIDVendorIDKey)
        let productID = intProperty(device, key: kIOHIDProductIDKey)
        let usagePage = intProperty(device, key: kIOHIDPrimaryUsagePageKey)
        guard JMGORemoteDeviceMatch.accepts(
            vendorID: vendorID,
            productID: productID,
            primaryUsagePage: usagePage
        ) else { return }

        let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        guard interfaces[key] == nil else { return }

        let openResult = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openResult == kIOReturnSuccess else {
            logger("JMGO HID device_open phase=failed status=\(openResult)")
            return
        }

        let serial = stringProperty(device, key: kIOHIDSerialNumberKey)
        let uniqueID = stringProperty(device, key: kIOHIDPhysicalDeviceUniqueIDKey)
        let locationID = intProperty(device, key: kIOHIDLocationIDKey)
        let productName = stringProperty(device, key: kIOHIDProductKey)
        let fingerprint = JMGORemoteDeviceMatch.fingerprint(
            serialNumber: serial,
            physicalUniqueID: uniqueID,
            locationID: locationID
        )
        let identity = RemoteHardwareDeviceIdentity(
            adapterID: Self.descriptor.adapterID,
            instanceID: fingerprint
        )

        let attached = AttachedInterface(
            device: device,
            identity: identity,
            fingerprint: fingerprint,
            systemName: productName
        )
        interfaces[key] = attached
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device,
            attached.reportBuffer,
            attached.reportBufferLength,
            jmgoInputReportCallback,
            context
        )

        let previousCount = interfaceCountByIdentity[identity, default: 0]
        interfaceCountByIdentity[identity] = previousCount + 1
        fingerprintByIdentity[identity] = fingerprint
        if let productName {
            systemNameByIdentity[identity] = productName
        }

        if previousCount == 0 {
            logger("JMGO HID connection=connected usage_page=\(usagePage ?? -1)")
            onConnection?(JMGORemoteConnection(
                device: identity,
                fingerprint: fingerprint,
                systemName: productName,
                isConnected: true
            ))
        }
    }

    fileprivate func deviceDidRemove(_ device: IOHIDDevice) {
        let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        guard let attached = interfaces.removeValue(forKey: key) else { return }
        IOHIDDeviceRegisterInputReportCallback(
            attached.device,
            attached.reportBuffer,
            attached.reportBufferLength,
            nil,
            nil
        )
        IOHIDDeviceClose(attached.device, IOOptionBits(kIOHIDOptionsTypeNone))

        let identity = attached.identity
        let remaining = max(0, (interfaceCountByIdentity[identity] ?? 1) - 1)
        if remaining == 0 {
            interfaceCountByIdentity.removeValue(forKey: identity)
            let cancelled = edgeTracker.cancel(
                device: identity,
                reason: "device_removed",
                timestampUptime: ProcessInfo.processInfo.systemUptime
            )
            for event in cancelled {
                onControlEvent?(event)
            }
            let fingerprint = fingerprintByIdentity.removeValue(forKey: identity) ?? attached.fingerprint
            let systemName = systemNameByIdentity.removeValue(forKey: identity) ?? attached.systemName
            logger("JMGO HID connection=disconnected reason=device_removed")
            onConnection?(JMGORemoteConnection(
                device: identity,
                fingerprint: fingerprint,
                systemName: systemName,
                isConnected: false
            ))
        } else {
            interfaceCountByIdentity[identity] = remaining
        }
    }

    fileprivate func handleInputReport(device: IOHIDDevice, reportID: UInt32, bytes: [UInt8]) {
        let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        guard let attached = interfaces[key],
              let controls = JMGORemoteControl.parseConsumerReport(reportID: reportID, bytes: bytes) else {
            return
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        let events = edgeTracker.consume(
            controls: controls,
            for: attached.identity,
            timestampUptime: uptime
        )
        for event in events {
            onControlEvent?(event)
        }
    }

    private func intProperty(_ device: IOHIDDevice, key: String) -> Int? {
        (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue
    }

    private func stringProperty(_ device: IOHIDDevice, key: String) -> String? {
        IOHIDDeviceGetProperty(device, key as CFString) as? String
    }
}

/// Read-only CoreBluetooth client for JMGO Controller battery (`180F/2A19`) and
/// auxiliary voice start/stop control notifications (`1920/2B00`).
///
/// Strictly never writes to vendor GATT characteristics (`2B01`, OTA, DFU) and never
/// logs MAC addresses, peripheral UUIDs, or raw GATT payloads.
final class JMGOBluetoothClient: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private static let batteryServiceUUID = CBUUID(string: "180F")
    private static let batteryLevelCharacteristicUUID = CBUUID(string: "2A19")
    private static let controlServiceUUID = CBUUID(string: "1920")
    private static let controlNotifyCharacteristicUUID = CBUUID(string: "2B00")
    private static let hidServiceUUID = CBUUID(string: "1812")

    var onBatteryLevel: ((Int) -> Void)?
    var onVoiceControlSignal: ((JMGOBLEVoiceControlSignal) -> Void)?
    var onBluetoothAvailability: ((Bool) -> Void)?

    private let queue = DispatchQueue(label: "com.hd838a.RemoteMic.jmgo.ble", qos: .utility)
    private let logger: (String) -> Void
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var isStarted = false
    private var reconnectWorkItem: DispatchWorkItem?

    init(logger: @escaping (String) -> Void = AppLogger.shared.write) {
        self.logger = logger
        super.init()
    }

    deinit {
        isStarted = false
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        let peripheralToCancel = peripheral
        let centralToUse = central
        peripheral?.delegate = nil
        peripheral = nil
        central?.delegate = nil
        central = nil
        if let peripheralToCancel, let centralToUse {
            queue.async {
                centralToUse.cancelPeripheralConnection(peripheralToCancel)
            }
        }
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.isStarted else { return }
            self.isStarted = true
            self.central = CBCentralManager(delegate: self, queue: self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isStarted = false
            self.reconnectWorkItem?.cancel()
            self.reconnectWorkItem = nil
            if let peripheral = self.peripheral, let central = self.central {
                central.cancelPeripheralConnection(peripheral)
            }
            self.peripheral?.delegate = nil
            self.peripheral = nil
            self.central?.delegate = nil
            self.central = nil
        }
    }

    func refreshConnectionIfNeeded() {
        queue.async { [weak self] in
            self?.connectToPairedPeripheralIfNeeded()
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let poweredOn = central.state == .poweredOn
        DispatchQueue.main.async { [weak self] in
            self?.onBluetoothAvailability?(poweredOn)
        }
        guard isStarted, poweredOn else { return }
        connectToPairedPeripheralIfNeeded()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard isStarted, peripheral.identifier == self.peripheral?.identifier else { return }
        logger("JMGO BLE phase=connected result=discovering_services")
        peripheral.delegate = self
        peripheral.discoverServices([Self.batteryServiceUUID, Self.controlServiceUUID])
    }

    func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        guard isStarted else { return }
        logger("JMGO BLE phase=failed reason=connect_failed")
        scheduleReconnect()
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        guard isStarted else { return }
        if peripheral.identifier == self.peripheral?.identifier {
            self.peripheral?.delegate = nil
            self.peripheral = nil
        }
        logger("JMGO BLE phase=disconnected")
        scheduleReconnect()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else { return }
        for service in services {
            if service.uuid == Self.batteryServiceUUID {
                peripheral.discoverCharacteristics([Self.batteryLevelCharacteristicUUID], for: service)
            } else if service.uuid == Self.controlServiceUUID {
                peripheral.discoverCharacteristics([Self.controlNotifyCharacteristicUUID], for: service)
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard error == nil, let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            if characteristic.uuid == Self.batteryLevelCharacteristicUUID {
                peripheral.readValue(for: characteristic)
                if characteristic.properties.contains(.notify) {
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            } else if characteristic.uuid == Self.controlNotifyCharacteristicUUID,
                      characteristic.properties.contains(.notify) {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let data = characteristic.value, !data.isEmpty else { return }
        if characteristic.uuid == Self.batteryLevelCharacteristicUUID {
            let level = min(100, max(0, Int(data[data.startIndex])))
            DispatchQueue.main.async { [weak self] in
                self?.onBatteryLevel?(level)
            }
        } else if characteristic.uuid == Self.controlNotifyCharacteristicUUID,
                  let signal = JMGOBLEVoiceControlSignal.parse(data) {
            DispatchQueue.main.async { [weak self] in
                self?.onVoiceControlSignal?(signal)
            }
        }
    }

    private func connectToPairedPeripheralIfNeeded() {
        guard isStarted, let central, central.state == .poweredOn else { return }
        if let existing = peripheral, existing.state == .connected || existing.state == .connecting {
            return
        }
        let candidates = central.retrieveConnectedPeripherals(
            withServices: [Self.controlServiceUUID, Self.hidServiceUUID, Self.batteryServiceUUID]
        )
        guard let target = candidates.first(where: { Self.isJMGOPeripheral($0) }) else {
            return
        }
        peripheral = target
        target.delegate = self
        central.connect(target, options: nil)
    }

    private func scheduleReconnect() {
        reconnectWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.connectToPairedPeripheralIfNeeded()
        }
        reconnectWorkItem = work
        queue.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private static func isJMGOPeripheral(_ peripheral: CBPeripheral) -> Bool {
        let name = (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name == "jmgo controller" || name.hasPrefix("jmgo ")
    }
}

/// Live voice audio client for JMGO Controller's 16 kHz mono SBC BLE HOGP stream.
///
/// Reuses `AppleRemotePacketLoggerClient` (and optionally `AppleRemoteHCIConfigurationClient`
/// when the privileged HCI service is installed) so raw Bluetooth ACL packets stay strictly
/// in memory, never hit disk, and are decoded into 16 kHz mono PCM via `JMGOSBCDecoder`.
///
/// Guarantees:
/// - Zero multi-packet delay on first word (decodes and emits immediately on first valid SBC packet).
/// - Never flushes in-flight SBC or main-queue PCM batches on normal release.
/// - Generation-isolated delivery so late packets from a finished session cannot pollute the next.
/// - Honest status reporting (`unavailable:hci_voice_tracing_disabled`, etc.) with zero fallback
///   to the Mac's built-in microphone.
final class JMGORemoteAudioClient {
    enum StreamReadiness: Equatable {
        case stopped
        case preparing
        case ready
        case unavailable(String)

        var diagnosticValue: String {
            switch self {
            case .stopped: return "stopped"
            case .preparing: return "preparing"
            case .ready: return "ready"
            case .unavailable(let reason): return "unavailable:\(reason)"
            }
        }
    }

    var onSamples: (([Int16]) -> Void)?
    var onReadinessChange: ((StreamReadiness) -> Void)?

    private let packetQueue = DispatchQueue(
        label: "com.hd838a.RemoteMic.jmgo.audioStream",
        qos: .userInitiated
    )
    private let logger: (String) -> Void
    private var hciConfigurationClient: AppleRemoteHCIConfigurationClient?
    private var packetLoggerClient: AppleRemotePacketLoggerClient?
    private var parser = JMGOXPCVoiceParser()
    private let decoder = JMGOSBCDecoder()
    private var captureGenerationGate = AppleRemoteAudioCaptureGenerationGate()
    private var packetCapturing = false
    private var captureStopping = false
    private var captureStopCompletions: [() -> Void] = []
    private var captureStopSequence: UInt64 = 0
    private var captureStopRequestedAt: DispatchTime?
    private var captureStartedAt: DispatchTime?
    private var firstPCMLogged = false
    private var pendingMainDeliveryBatchCount = 0
    private var pendingMainDeliverySampleCount = 0
    private var captureTailQuietReached = false
    private var rawPacketCount = 0
    private var sbcFrameCount = 0
    private var decodedSampleCount = 0
    private var closingDecodedSampleCount = 0
    private var stopping = false
    private var usingPrivilegedHCIHelper = false
    private(set) var readiness: StreamReadiness = .stopped

    init(logger: @escaping (String) -> Void = AppLogger.shared.write) {
        self.logger = logger
    }

    deinit {
        stopping = true
        packetLoggerClient?.stop()
        packetLoggerClient = nil
        hciConfigurationClient?.stop()
        hciConfigurationClient = nil
        usingPrivilegedHCIHelper = false
    }

    func start() {
        guard packetLoggerClient == nil, hciConfigurationClient == nil else { return }
        stopping = false
        updateReadiness(.preparing)
        logger("JMGO AUDIO packet_stream phase=preparing_hci")

        let helperClient = AppleRemoteHCIConfigurationClient()
        hciConfigurationClient = helperClient
        helperClient.prepare { [weak self] result in
            DispatchQueue.main.async {
                guard let self, !self.stopping else { return }
                switch result {
                case .ready:
                    self.usingPrivilegedHCIHelper = true
                    self.logger("JMGO AUDIO packet_stream phase=hci_ready source=privileged_helper")
                    self.startPacketLogger()
                case .failed(let reason):
                    // In public/local builds without the signed privileged HCI daemon,
                    // still attempt direct BTPacketLogger connection (succeeds when the
                    // user enabled Bluetooth HCI traces or Apple's Bluetooth Logging Profile).
                    self.hciConfigurationClient?.stop()
                    self.hciConfigurationClient = nil
                    self.usingPrivilegedHCIHelper = false
                    self.logger("JMGO AUDIO packet_stream phase=helper_unavailable reason=\(reason) fallback=direct_packetlogger")
                    self.startPacketLogger()
                }
            }
        }
    }

    func stop() {
        stopping = true
        forceCompleteCaptureStop(reason: "client_stop")
        packetLoggerClient?.stop()
        packetLoggerClient = nil
        hciConfigurationClient?.stop()
        hciConfigurationClient = nil
        usingPrivilegedHCIHelper = false
        updateReadiness(.stopped)
    }

    @discardableResult
    func beginCapture() -> Bool {
        guard readiness == .ready else { return false }
        let generation = packetQueue.sync { () -> UInt64? in
            guard !captureStopping else { return nil }
            parser.reset()
            decoder.reset()
            packetCapturing = true
            rawPacketCount = 0
            sbcFrameCount = 0
            decodedSampleCount = 0
            closingDecodedSampleCount = 0
            captureStartedAt = .now()
            firstPCMLogged = false
            return captureGenerationGate.begin()
        }
        guard let generation else { return false }
        logger("JMGO AUDIO capture=started source=jmgo_remote_microphone generation=\(generation)")
        return true
    }

    func resumeCaptureIfStopping() -> Bool {
        guard readiness == .ready else { return false }
        let resumed = packetQueue.sync { () -> (generation: UInt64, closingSamples: Int)? in
            guard captureStopping, let generation = captureGenerationGate.resume() else {
                return nil
            }
            let closingSamples = closingDecodedSampleCount
            captureStopping = false
            captureStopCompletions.removeAll()
            captureStopSequence &+= 1
            captureStopRequestedAt = nil
            closingDecodedSampleCount = 0
            captureTailQuietReached = false
            return (generation, closingSamples)
        }
        guard let resumed else { return false }
        logger(
            "JMGO AUDIO capture_stop phase=cancelled result=resumed_by_new_press " +
                "generation=\(resumed.generation) closing_samples=\(resumed.closingSamples)"
        )
        return true
    }

    /// Notify that the remote's BLE `1920/2B00` control channel reported Voice Stop (`07 FC 07`),
    /// allowing tail quiet settlement to complete promptly once in-flight SBC frames drain.
    func noteHardwareVoiceStopSignal() {
        packetQueue.async { [weak self] in
            guard let self, self.captureStopping else { return }
            self.scheduleCaptureTailSettlementOnQueue(reason: "ble_voice_stop", quietDelay: 0.14)
        }
    }

    func stopCapture(completion: @escaping () -> Void = {}) {
        let stopRequest = packetQueue.sync { () -> (alreadyStopping: Bool, generation: UInt64?) in
            if captureStopping {
                captureStopCompletions.append(completion)
                return (true, nil)
            }
            guard captureGenerationGate.phase == .active else { return (false, nil) }
            captureStopping = true
            captureStopCompletions = [completion]
            captureStopRequestedAt = .now()
            closingDecodedSampleCount = 0
            captureTailQuietReached = false
            return (false, captureGenerationGate.beginClosing())
        }
        if stopRequest.alreadyStopping { return }
        guard let generation = stopRequest.generation else {
            completion()
            return
        }
        logger("JMGO AUDIO capture_stop phase=requested generation=\(generation)")
        packetQueue.async { [weak self] in
            self?.scheduleCaptureTailSettlementOnQueue(reason: "tail_pcm_quiet", quietDelay: 0.22)
        }
        scheduleCaptureStopWatchdog(generation: generation)
    }

    private func startPacketLogger() {
        guard packetLoggerClient == nil else { return }
        let client = AppleRemotePacketLoggerClient(
            stateQueue: packetQueue,
            callbackQueue: .main,
            allowsPacketAsAuthorization: true,
            sealAuthorizationRight: { [weak self] completion in
                guard let self else {
                    completion(false)
                    return
                }
                if self.usingPrivilegedHCIHelper {
                    self.hciConfigurationClient?.sealAuthorizationRight(completion: completion)
                        ?? completion(false)
                } else {
                    completion(true)
                }
            },
            onPacket: { [weak self] packet in
                self?.handlePacketInline(packet)
            },
            onEvent: { [weak self] event in
                self?.handlePacketStreamEvent(event)
            }
        )
        packetLoggerClient = client
        client.start()
    }

    private func handlePacketStreamEvent(_ event: AppleRemotePacketLoggerClient.Event) {
        guard !stopping else { return }
        switch event {
        case .connecting:
            updateReadiness(.preparing)
            logger("JMGO AUDIO packet_stream phase=connecting")
        case .requiresAuthorization:
            if usingPrivilegedHCIHelper {
                updateReadiness(.preparing)
                logger("JMGO AUDIO packet_stream phase=authorization_requested")
                packetLoggerClient?.requestAuthorization()
            } else {
                // Without the privileged helper, do not silently trigger unexpected admin prompts.
                failPacketStream(reason: "hci_voice_tracing_disabled")
            }
        case .authorizing:
            updateReadiness(.preparing)
            logger("JMGO AUDIO packet_stream phase=authorizing")
        case .authorized:
            updateReadiness(.ready)
            logger("JMGO AUDIO packet_stream phase=ready result=authorized")
        case .profileRequired:
            failPacketStream(reason: "hci_voice_tracing_disabled")
        case .stopped:
            failPacketStream(reason: "packet_stream_stopped")
        case .failed(let failure):
            failPacketStream(reason: "packet_stream_\(failure.diagnosticCode)")
        }
    }

    private func failPacketStream(reason: String) {
        forceCompleteCaptureStop(reason: reason)
        updateReadiness(.unavailable(reason))
        logger("JMGO AUDIO packet_stream phase=failed reason=\(reason)")
    }

    private func updateReadiness(_ newReadiness: StreamReadiness) {
        guard readiness != newReadiness else { return }
        readiness = newReadiness
        onReadinessChange?(newReadiness)
    }

    private func handlePacketInline(_ packet: Data) {
        guard packetCapturing else { return }
        rawPacketCount += 1
        let frames = parser.ingestXPCPacket(packet)
        guard !frames.isEmpty else { return }

        var batchSamples: [Int16] = []
        batchSamples.reserveCapacity(frames.count * 128)
        for frame in frames {
            sbcFrameCount += 1
            if let samples = decoder.decodeFrame(frame, verifyCRC: false), !samples.isEmpty {
                batchSamples.append(contentsOf: samples)
            }
        }
        guard !batchSamples.isEmpty else { return }

        decodedSampleCount += batchSamples.count
        if !firstPCMLogged {
            firstPCMLogged = true
            let latencyMs = captureStartedAt.map { Self.elapsedMilliseconds(since: $0) } ?? 0
            logger(
                "JMGO AUDIO first_pcm trigger_down_to_first_pcm_ms=\(latencyMs) " +
                    "samples=\(batchSamples.count)"
            )
        }
        if captureStopping {
            closingDecodedSampleCount += batchSamples.count
            captureTailQuietReached = false
            scheduleCaptureTailSettlementOnQueue(reason: "tail_pcm_quiet", quietDelay: 0.22)
        }
        pendingMainDeliveryBatchCount += 1
        pendingMainDeliverySampleCount += batchSamples.count
        deliverSamples(batchSamples, generation: captureGenerationGate.generation)
    }

    private func deliverSamples(_ samples: [Int16], generation: UInt64) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let accepted = self.packetQueue.sync { () -> Bool in
                let isAccepted = self.captureGenerationGate.accepts(generation)
                self.pendingMainDeliveryBatchCount = max(0, self.pendingMainDeliveryBatchCount - 1)
                self.pendingMainDeliverySampleCount = max(0, self.pendingMainDeliverySampleCount - samples.count)
                return isAccepted
            }
            if accepted {
                self.onSamples?(samples)
            }
            self.packetQueue.async { [weak self] in
                guard let self,
                      self.captureStopping,
                      self.captureTailQuietReached,
                      self.pendingMainDeliveryBatchCount == 0 else { return }
                self.completeCaptureStopOnQueue(reason: "main_delivery_drained", forced: false)
            }
        }
    }

    private func scheduleCaptureTailSettlementOnQueue(reason: String, quietDelay: TimeInterval) {
        guard captureStopping else { return }
        captureStopSequence &+= 1
        let sequence = captureStopSequence
        packetQueue.asyncAfter(deadline: .now() + quietDelay) { [weak self] in
            guard let self,
                  self.captureStopping,
                  self.captureStopSequence == sequence else { return }
            if self.pendingMainDeliveryBatchCount > 0 {
                self.captureTailQuietReached = true
                return
            }
            self.completeCaptureStopOnQueue(reason: reason, forced: false)
        }
    }

    private func scheduleCaptureStopWatchdog(generation: UInt64) {
        packetQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self,
                  self.captureStopping,
                  self.captureGenerationGate.generation == generation else { return }
            self.completeCaptureStopOnQueue(reason: "tail_drain_timeout", forced: true)
        }
    }

    private func completeCaptureStopOnQueue(reason: String, forced: Bool) {
        guard captureStopping else { return }
        let elapsedMs = captureStopRequestedAt.map { Self.elapsedMilliseconds(since: $0) } ?? 0
        let interruptedSamples = forced ? pendingMainDeliverySampleCount : 0
        let completionMode = forced ? "forced" : "normal"
        packetCapturing = false
        captureStopping = false
        captureStopRequestedAt = nil
        captureTailQuietReached = false
        captureStopSequence &+= 1
        let generation = captureGenerationGate.stop()
        let completions = captureStopCompletions
        captureStopCompletions.removeAll()
        logger(
            "JMGO AUDIO capture_stop phase=completed completion=\(completionMode) " +
                "reason=\(reason) generation=\(generation) drain_ms=\(elapsedMs) " +
                "raw_packets=\(rawPacketCount) sbc_frames=\(sbcFrameCount) " +
                "decoded_samples=\(decodedSampleCount) closing_samples=\(closingDecodedSampleCount) " +
                "audio_interrupted_samples=\(interruptedSamples)"
        )
        DispatchQueue.main.async {
            completions.forEach { $0() }
        }
    }

    private func forceCompleteCaptureStop(reason: String) {
        packetQueue.async { [weak self] in
            guard let self else { return }
            if self.captureStopping {
                self.completeCaptureStopOnQueue(reason: reason, forced: true)
            } else if self.packetCapturing {
                self.packetCapturing = false
                let generation = self.captureGenerationGate.stop()
                self.logger(
                    "JMGO AUDIO capture=stopped completion=forced reason=\(reason) " +
                        "generation=\(generation) decoded_samples=\(self.decodedSampleCount)"
                )
            }
        }
    }

    private static func elapsedMilliseconds(since start: DispatchTime) -> Int {
        let nanos = DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds
        return Int(nanos / 1_000_000)
    }
}
