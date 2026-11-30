#if SAYALL_PUBLIC_CHROMECAST
// Adapted from itinglight/remote-mic-app (GPL-3.0), with G9N9N identity and lifecycle hardening.
import CoreBluetooth
import Foundation
import IOKit.hid

// 公开兼容驱动：私有包 `SayAllChromecast` 未编入时，由本文件向 `ChromecastFeatureIntegration`
// 提供同一组回调（连接状态、语音开始/结束、PCM、普通按键边沿）。
//
// 协议依据公开资料与开源实现 vibe-mote（MIT，Windows/Python）的真机记录：
// - 语音走 ATVV（服务 AB5E0001）：连接后向 AB5E0002 写一次 GET_CAPS，
//   AB5E0004 通知首字节 0x04 = 开始说话、0x00 = 结束；AB5E0003 通知为 16 kHz IMA ADPCM，
//   高 nibble 在前、跨帧连续。手势语义见 `ChromecastPublicVoiceArbiter`。
// - 按键走 HID Consumer Control：`[reportID] [usage_lo] [usage_hi]`，usage 为 0 表示全部松开。
//
// 本驱动不读取、不依赖任何第三方 App 的私有数据；只使用 CoreBluetooth 与 IOKit HID 公开 API。

// MARK: - 纯协议逻辑（可单测）

enum ChromecastPublicProtocol {
    /// Google 的 USB-IF 厂商 ID。Chromecast / Google TV 遥控器的 HID 设备都使用它。
    static let googleVendorID = 0x18D1
    /// 私有包实测过的 Chromecast with Google TV 遥控器产品 ID；运行时还会补入实际看到的产品 ID。
    static let knownProductIDs: Set<Int> = [0x9450]

    /// GET_CAPS（ATVV v1.0，16 kHz）。macOS 真机记录：本型号应答 `version=0x0100 codec=2 interaction=0x03`。
    /// （vibe-mote 在 Windows 上用 v0.4 握手；macOS 上维护者已验证 v1.0 路径，这里沿用后者。）
    static let getCapabilities = ATVVProtocol.getCapabilitiesV10

    static let consumerUsagePage: UInt64 = 0x0C
    /// Consumer Control usage → 按键（14/14，来自 vibe-mote 的受控采集）。
    /// 信源键以 macOS 真机为准（2026-11-09：数组下标 17 → `0x0089` Media Select TV），不是 vibe-mote 记录的 `0x0189`。
    static let usageToControl: [UInt16: ChromecastRemoteControl] = [
        0x019E: .power,
        0x0089: .input,
        0x0189: .input,
        0x0042: .up,
        0x0043: .down,
        0x0044: .left,
        0x0045: .right,
        0x0041: .select,
        0x0224: .back,
        0x0223: .home,
        0x00E9: .volumeUp,
        0x00EA: .volumeDown,
        0x00E2: .mute,
        0x0077: .youtube,
        0x0078: .netflix,
    ]

    static func directConsumerUsage(reportID: UInt32, data: Data) -> UInt16? {
        guard reportID == 2 else { return nil }
        let bytes = Array(data)
        if bytes.count == 3, bytes[0] == 2 { return UInt16(bytes[1]) | UInt16(bytes[2]) << 8 }
        if bytes.count == 2 { return UInt16(bytes[0]) | UInt16(bytes[1]) << 8 }
        return nil
    }

    /// 宿主原生按键屏蔽用的 HID 源（Consumer 页 usage）。
    static var nativeInputSources: [UInt64] {
        usageToControl.keys.sorted().map { consumerUsagePage << 32 | UInt64($0) }
    }

    /// Name narrows discovery only; DIS manufacturer and model prove admission.
    static func isChromecastRemoteName(_ name: String?) -> Bool {
        guard let name else { return false }
        if ForeignVoiceRemoteProduct.isRejected(name: name) { return true }
        let normalized = name.lowercased()
        return normalized.contains("chromecast") || normalized.contains("google tv")
    }
}

/// IOKit element 级输入值 → 普通按键边沿（纯状态机，可单测）。
///
/// macOS 真机上本遥控器的 Consumer 报文是数组型：原始字节是下标（确定键 `01 07 00`）而不是 usage，
/// 不能自行按 16 位 usage 解析原始报文。IOKit 已按报告描述符把下标解析为 element 的 usage 与 0/1 值，
/// 这里只消费解析结果；数组容器本身（`usage=0xffffffff`）、其他页和表外 usage 一律忽略。
struct ChromecastPublicHIDValueTracker {
    struct Edge: Equatable {
        let usage: UInt16
        let phase: ChromecastRemoteControlPhase
    }

    private(set) var pressedUsages = Set<UInt16>()

    mutating func handle(usagePage: UInt32, usage: UInt32, value: Int) -> [Edge] {
        guard UInt64(usagePage) == ChromecastPublicProtocol.consumerUsagePage,
              usage <= UInt32(UInt16.max) else { return [] }
        let usage = UInt16(usage)
        guard ChromecastPublicProtocol.usageToControl[usage] != nil else { return [] }
        if value != 0 {
            guard pressedUsages.insert(usage).inserted else { return [] }
            return [Edge(usage: usage, phase: .began)]
        }
        guard pressedUsages.remove(usage) != nil else { return [] }
        return [Edge(usage: usage, phase: .ended)]
    }

    /// Clear held state and return a representative usage for host-wide cancellation.
    mutating func cancelAll() -> UInt16? {
        let first = pressedUsages.sorted().first
        pressedUsages.removeAll()
        return first
    }
}

// MARK: - 驱动

/// 公开 Chromecast 驱动。全部回调都在主线程发出，与私有包的约定一致。
final class ChromecastPublicRemoteDriver: NSObject {
    /// 运行时实际看到的 Google HID 产品 ID，供宿主原生按键屏蔽枚举系统服务。

    var onStatusChange: ((ChromecastLinkStatus) -> Void)?
    var onDeclaredCapabilitiesChange: ((ChromecastDeclaredCapabilities) -> Void)?
    var onVoiceSustain: (() -> Void)?
    var onVoiceStart: (() -> Void)?
    var onVoiceStop: ((ChromecastVoiceEndReason) -> Void)?
    var onControlEvent: ((ChromecastRemoteControlEvent) -> Void)?
    var onHIDPresenceChange: ((Bool) -> Void)?
    var onSamples: (([Int16], Int) -> Void)?
    var onLog: ((String) -> Void)?
    var prepareNativeInput: (([UInt64]) -> Bool)?
    var restoreNativeInput: (() -> Void)?

    /// 公开驱动支持「按住说话」与「按一次说话」（宿主 MIC_OPEN 持续流）。不读电池、无触摸面。
    static let declaredCapabilities: ChromecastDeclaredCapabilities = [
        .controlEdges, .voiceStream, .toggleVoiceGesture,
    ]
    /// 规范 4.6.1：远端音频传输超时 15 s~1 min，持续流期间按此间隔续流。
    private static let extendInterval: TimeInterval = 10

    private var running = false
    /// This adapter admits the measured ATVV v1.0 / 16 kHz Jieli profile only.
    private var remoteProtocolVersion: UInt16 = 0x0100
    private var currentDeclaredCapabilities: ChromecastDeclaredCapabilities {
        Self.declaredCapabilities(protocolVersion: remoteProtocolVersion)
    }

    static func declaredCapabilities(protocolVersion: UInt16) -> ChromecastDeclaredCapabilities {
        protocolVersion >= 0x0100 ? declaredCapabilities : [.controlEdges, .voiceStream]
    }
    private var status: ChromecastLinkStatus = .disabled {
        didSet {
            guard oldValue != status else { return }
            onStatusChange?(status)
            onDeclaredCapabilitiesChange?(status.isConnected ? currentDeclaredCapabilities : [])
        }
    }

    // ATVV / CoreBluetooth
    private static let serviceUUID = CBUUID(string: ATVVProtocol.serviceUUID)
    private static let transmitUUID = CBUUID(string: ATVVProtocol.transmitUUID)
    private static let audioUUID = CBUUID(string: ATVVProtocol.audioUUID)
    private static let controlUUID = CBUUID(string: ATVVProtocol.controlUUID)
    private static let retryDelay: TimeInterval = 3
    private static let scanWindow: TimeInterval = 8

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var transmit: CBCharacteristic?
    private var audio: CBCharacteristic?
    private var control: CBCharacteristic?
    private var retryWorkItem: DispatchWorkItem?
    private var loggedAdvertisingRemote = false
    private var scanTimeoutWorkItem: DispatchWorkItem?
    private var arbiter = ChromecastPublicVoiceArbiter()
    private var extendTimer: Timer?
    private let decoder = IMAADPCMDecoder()
    private var accumulator = FrameAccumulator()
    private var frameSize = 247
    private var sessionSamples = 0
    private var drainWork: DispatchWorkItem?
    private var reopenWork: DispatchWorkItem?
    private var streamWatchdog: DispatchWorkItem?
    private var handshakeTimeout: DispatchWorkItem?
    private var manufacturer: String?
    private var modelNumber: String?
    private var admitted = false
    private var capsSent = false
    private var identitySerial: Data?
    private var serialCharacteristic: CBCharacteristic?
    private static let serialUUID = CBUUID(string: "2A25")
    private let controls = ChromecastHCIController()
    private(set) var controlInputStatusKey = "button_mapping.status.system_managed"

    override init() {
        super.init()
        controls.onLog = { [weak self] in self?.log($0) }
        controls.requestIdentityRead = { [weak self] in
            guard let self, let peripheral = self.peripheral, let serial = self.serialCharacteristic else { return }
            peripheral.readValue(for: serial)
        }
        controls.onState = { [weak self] state in
            guard let self else { return }
            switch state {
            case .configurationRequired: self.controlInputStatusKey = "chromecast.buttons.component_required"
            case .preparing: self.controlInputStatusKey = "chromecast.buttons.preparing"
            case .ready: self.controlInputStatusKey = "chromecast.buttons.ready"
            case .failed: self.controlInputStatusKey = "chromecast.buttons.unavailable"
            case .stopped: self.controlInputStatusKey = "button_mapping.status.system_managed"
            }
            self.onHIDPresenceChange?(self.isHIDRemotePresent)
        }
        controls.onControl = { [weak self] control, phase in
            guard let self, Self.shouldDeliverControl(phase: phase, running: self.running,
                mappingEnabled: self.mappingEnabled, nativeInputPrepared: self.nativeInputPrepared) else { return }
            self.controlSequence &+= 1
            self.log("CHROMECAST CONTROL phase=\(phase.rawValue) control=\(control.rawValue) source=hci")
            self.onControlEvent?(ChromecastRemoteControlEvent(control: control, phase: phase,
                sequence: self.controlSequence, cancellationReason: phase == .cancelled ? "link_unavailable" : nil))
        }
    }

    static func shouldDeliverControl(phase: ChromecastRemoteControlPhase, running: Bool,
                                    mappingEnabled: Bool, nativeInputPrepared: Bool) -> Bool {
        phase == .cancelled || (running && mappingEnabled && nativeInputPrepared)
    }

    private func startControlsIfReady() {
        guard running, mappingEnabled, admitted, status.isConnected,
              nativeInputPrepared, let serial = identitySerial else { return }
        controls.start(serial: serial)
    }
    private var rejected = Set<UUID>()
    private static let disUUID = CBUUID(string: "180A")
    private static let modelUUID = CBUUID(string: "2A24")
    private static let manufacturerUUID = CBUUID(string: "2A29")

    static func admits(manufacturer: String?, model: String?) -> Bool {
        manufacturer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "zhuhai_jieli"
            && model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "hid_mouse"
    }
    private var voiceGeneration = 0
    private var sessionFrameCount = 0
    private var sessionStartedAt: TimeInterval = 0

    // HID
    private var hidManager: IOHIDManager?
    private var hidDevices: [IOHIDDevice] = []
    private var hidReportContexts: [ObjectIdentifier: ChromecastPublicHIDReportContext] = [:]
    private var valueTrackers: [ObjectIdentifier: ChromecastPublicHIDValueTracker] = [:]
    private var controlSequence = 0
    /// 只为每个表外 Consumer usage 记一次诊断，避免刷屏。
    private var loggedUnmappedUsages = Set<UInt32>()
    private var mappingEnabled = false
    private var nativeInputPrepared = false
    private var hidInputObserved = false
    var isControlInputReady: Bool { nativeInputPrepared && (controls.isReady || hidInputObserved) }

    // MARK: 生命周期

    func start() {
        guard !running else { return }
        running = true
        log("CHROMECAST PUBLIC phase=started driver=public")
        startHID()
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main)
        } else {
            beginDiscovery(reason: "start")
        }
        if status == .disabled || status == .unavailable { status = .searching }
    }

    func stop() {
        guard running else { return }
        running = false
        endVoiceIfNeeded(reason: .hostStop)
        cancelRetry()
        cancelScanTimeout()
        if let central, central.isScanning { central.stopScan() }
        if let peripheral, let central { central.cancelPeripheralConnection(peripheral) }
        resetPeripheral()
        stopHID()
        status = .disabled
        log("CHROMECAST PUBLIC phase=stopped")
    }

    func reconnect() {
        guard running else { return }
        log("CHROMECAST PUBLIC phase=reconnect reason=user")
        endVoiceIfNeeded(reason: .cancelled("reconnect"))
        if let peripheral, let central { central.cancelPeripheralConnection(peripheral) }
        resetPeripheral()
        status = .searching
        scheduleRetry(reason: "user_reconnect")
        stopHID()
        startHID()
    }

    func setControlMappingEnabled(_ enabled: Bool) {
        guard mappingEnabled != enabled else { return }
        mappingEnabled = enabled
        log("CHROMECAST PUBLIC HID mapping=\(enabled)")
        if enabled {
            prepareNativeInputIfNeeded()
            startControlsIfReady()
        } else {
            controls.stop()
            cancelPressedControls(reason: "mapping_disabled")
            nativeInputPrepared = false
            restoreNativeInput?()
            onHIDPresenceChange?(isHIDRemotePresent)
        }
    }

    var isHIDRemotePresent: Bool { !hidDevices.isEmpty }

    func setVoiceMode(_ requested: ChromecastVoiceMode) {
        let mode: ChromecastVoiceMode = remoteProtocolVersion < 0x0100 ? .hold : requested
        guard arbiter.mode != mode else { return }
        // 模式切换不打断进行中的会话：先由宿主结束，再在下次按下时按新模式解释。
        if arbiter.recognitionOpen {
            decodePartial()
            perform(arbiter.hostEnded())
            finishVoice(reason: .cancelled("mode_changed"))
        }
        arbiter.mode = mode
        log("CHROMECAST PUBLIC VOICE mode=\(mode.rawValue)")
    }

    func notifyHostVoiceSessionEnded() {
        guard arbiter.recognitionOpen else { return }
        cancelVoiceTimers()
        let interrupted = accumulator.pending.count * 2
        accumulator.reset()
        perform(arbiter.hostEnded())
        stopExtendTimer()
        log("CHROMECAST PUBLIC VOICE phase=cancelled completion=forced reason=host_ended audio_interrupted_samples=\(interrupted)")
    }

    // MARK: 蓝牙发现与连接

    private func beginDiscovery(reason: String) {
        guard running, let central, central.state == .poweredOn, peripheral == nil else { return }
        cancelRetry()
        // 遥控器被系统 HID 连着时不广播：先看系统已连接的 ATVV 设备，再退回扫描。
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.serviceUUID])
        if let candidate = connected.first(where: { !rejected.contains($0.identifier) && ChromecastPublicProtocol.isChromecastRemoteName($0.name) }) {
            log("CHROMECAST PUBLIC BLE source=system_connected reason=\(reason) candidates=\(connected.count)")
            connect(candidate)
            return
        }
        status = .searching
        log("CHROMECAST PUBLIC BLE phase=scanning reason=\(reason) system_candidates=\(connected.count)")
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.peripheral == nil else { return }
            self.central?.stopScan()
            self.log("CHROMECAST PUBLIC BLE phase=scan_timeout result=retrying")
            self.scheduleRetry(reason: "scan_timeout")
        }
        scanTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.scanWindow, execute: work)
    }

    private func connect(_ candidate: CBPeripheral) {
        guard let central else { return }
        cancelScanTimeout()
        if central.isScanning { central.stopScan() }
        peripheral = candidate
        candidate.delegate = self
        status = .connecting
        central.connect(candidate, options: nil)
        let timeout = DispatchWorkItem { [weak self, weak candidate] in
            guard let self, let candidate, self.running, self.peripheral === candidate else { return }
            self.central?.cancelPeripheralConnection(candidate)
            self.handleLinkLost(reason: "handshake_timeout")
        }
        handshakeTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
    }

    private func resetPeripheral() {
        handshakeTimeout?.cancel()
        handshakeTimeout = nil
        cancelVoiceTimers()
        controls.stop()
        identitySerial = nil
        serialCharacteristic = nil
        admitted = false
        capsSent = false
        manufacturer = nil
        modelNumber = nil
        peripheral?.delegate = nil
        peripheral = nil
        transmit = nil
        audio = nil
        control = nil
        remoteProtocolVersion = 0x0100
        let mode = arbiter.mode
        arbiter = ChromecastPublicVoiceArbiter()
        arbiter.mode = mode
        stopExtendTimer()
    }

    private func scheduleRetry(reason: String) {
        guard running else { return }
        cancelRetry()
        let work = DispatchWorkItem { [weak self] in
            self?.beginDiscovery(reason: reason)
        }
        retryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retryDelay, execute: work)
    }

    private func cancelRetry() {
        retryWorkItem?.cancel()
        retryWorkItem = nil
    }

    private func cancelScanTimeout() {
        scanTimeoutWorkItem?.cancel()
        scanTimeoutWorkItem = nil
    }

    private func handleLinkLost(reason: String) {
        endVoiceIfNeeded(reason: .cancelled("link_unavailable"))
        resetPeripheral()
        if running {
            status = .disconnected
            scheduleRetry(reason: reason)
        }
    }

    private func subscribeIfReady(_ peripheral: CBPeripheral) {
        guard admitted, let audio, let control else { return }
        // 音频订阅必须先于控制订阅，避免丢掉起始帧。
        peripheral.setNotifyValue(true, for: audio)
        peripheral.setNotifyValue(true, for: control)
    }

    private func sendCapabilities(_ peripheral: CBPeripheral) {
        guard let transmit else {
            log("CHROMECAST PUBLIC ATVV caps=skipped reason=no_transmit")
            return
        }
        let type: CBCharacteristicWriteType = transmit.properties.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        peripheral.writeValue(ChromecastPublicProtocol.getCapabilities, for: transmit, type: type)
        log("CHROMECAST PUBLIC ATVV caps=sent version=1.0")
    }

    // MARK: 语音

    private func handleControlNotification(_ data: Data) {
        if data.first == 0x0B {
            guard admitted, let caps = ATVVCapabilities.parse(data), caps.version >= 0x0100,
                  caps.codecs & 0x02 != 0, caps.frameSize > 0, caps.frameSize <= 4096,
                  ATVVProtocol.supportsAudio(sampleRate: caps.sampleRate) else {
                status = .unsupported(reason: "unsupported_atvv_capabilities")
                return
            }
            remoteProtocolVersion = caps.version
            frameSize = caps.frameSize
            handshakeTimeout?.cancel()
            handshakeTimeout = nil
            log("CHROMECAST PUBLIC ATVV phase=ready frame_bytes=\(frameSize) codec=2")
            status = .connected(displayName: peripheral?.name ?? "")
            startControlsIfReady()
            return
        }
        guard status.isConnected else { return }
        perform(arbiter.handleControl(data))
    }

    private func perform(_ actions: [ChromecastPublicVoiceArbiter.Action]) {
        for action in actions {
            switch action {
            case .startRecognition:
                cancelVoiceTimers()
                voiceGeneration &+= 1
                sessionFrameCount = 0
                sessionSamples = 0
                sessionStartedAt = ProcessInfo.processInfo.systemUptime
                decoder.reset()
                accumulator.reset()
                onVoiceStart?()
                // The host can synchronously reject a session (e.g. missing audio output).
                if arbiter.recognitionOpen { startExtendTimer() }
            case .sustain:
                onVoiceSustain?()
                streamWatchdog?.cancel()
            case .stopRecognition(let reason):
                finishVoice(reason: reason)
            case .drain(let reason):
                reopenWork?.cancel()
                let generation = voiceGeneration
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.voiceGeneration == generation else { return }
                    self.perform(self.arbiter.completeDrain())
                }
                drainWork?.cancel()
                drainWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
                log("CHROMECAST PUBLIC VOICE phase=draining reason=\(reason.logToken)")
            case .reopen:
                let generation = voiceGeneration
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.voiceGeneration == generation,
                          self.arbiter.awaitingOpen, self.arbiter.recognitionOpen else { return }
                    self.decodePartial()
                    self.decoder.reset()
                    self.write(Data([0x0C, 0x00]))
                    let timeout = DispatchWorkItem { [weak self] in
                        guard let self, self.voiceGeneration == generation, self.arbiter.awaitingOpen else { return }
                        self.endVoiceIfNeeded(reason: .cancelled("stream_open_timeout"))
                    }
                    self.streamWatchdog = timeout
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: timeout)
                }
                reopenWork?.cancel()
                reopenWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
            case .write(let command):
                write(command)
            case .resync(let predictor, let stepIndex):
                decodePartial()
                decoder.reset(predictor: predictor, stepIndex: stepIndex)
            }
        }
    }

    private func cancelVoiceTimers() {
        drainWork?.cancel()
        drainWork = nil
        reopenWork?.cancel()
        reopenWork = nil
        streamWatchdog?.cancel()
        streamWatchdog = nil
    }

    private func write(_ command: Data) {
        guard let peripheral, let transmit, peripheral.state == .connected else {
            log("CHROMECAST PUBLIC ATVV write=skipped reason=not_connected bytes=\(command.map { String(format: "%02x", $0) }.joined())")
            return
        }
        let type: CBCharacteristicWriteType = transmit.properties.contains(.writeWithoutResponse)
            ? .withoutResponse : .withResponse
        peripheral.writeValue(command, for: transmit, type: type)
        log("CHROMECAST PUBLIC ATVV written bytes=\(command.map { String(format: "%02x", $0) }.joined())")
    }

    private func startExtendTimer() {
        stopExtendTimer()
        let timer = Timer(timeInterval: Self.extendInterval, repeats: true) { [weak self] _ in
            guard let self, self.arbiter.recognitionOpen else {
                self?.stopExtendTimer()
                return
            }
            if let command = self.arbiter.extendCommand { self.write(command) }
        }
        RunLoop.main.add(timer, forMode: .common)
        extendTimer = timer
    }

    private func stopExtendTimer() {
        extendTimer?.invalidate()
        extendTimer = nil
    }

    private func handleAudioNotification(_ data: Data) {
        guard arbiter.recognitionOpen, !data.isEmpty, data.count <= 4096 else { return }
        for frame in accumulator.append(data, frameSize: frameSize) { decode(frame) }
    }

    private func decode(_ frame: Data) {
        let samples = PCMPostprocessor.process(decoder.decode(frame), gainDB: 0)
        if sessionFrameCount == 0 {
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - sessionStartedAt) * 1000)
            log("CHROMECAST PUBLIC VOICE phase=first_pcm generation=\(voiceGeneration) trigger_down_to_first_pcm_ms=\(elapsed)")
        }
        sessionFrameCount += 1
        sessionSamples += samples.count
        onSamples?(samples, voiceGeneration)
    }

    private func decodePartial() {
        let tail = accumulator.pending
        accumulator.reset()
        if !tail.isEmpty { decode(tail) }
    }

    private func finishVoice(reason: ChromecastVoiceEndReason) {
        cancelVoiceTimers()
        stopExtendTimer()
        // Decode every remaining ADPCM byte before delivering the stop edge.
        decodePartial()
        log("CHROMECAST PUBLIC VOICE phase=stopped generation=\(voiceGeneration) "
            + "completion=\(reason.isNormal ? "normal" : "forced") reason=\(reason.logToken) "
            + "audio_packets=\(sessionFrameCount) samples=\(sessionSamples) audio_pending_samples=0")
        onVoiceStop?(reason)
    }

    private func endVoiceIfNeeded(reason: ChromecastVoiceEndReason) {
        guard arbiter.recognitionOpen else {
            perform(arbiter.hostEnded())
            return
        }
        cancelVoiceTimers()
        decodePartial()
        perform(arbiter.hostEnded())
        stopExtendTimer()
        finishVoice(reason: reason)
    }

    // MARK: HID

    private func startHID() {
        guard hidManager == nil else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(
            manager,
            [kIOHIDVendorIDKey as String: ChromecastPublicProtocol.googleVendorID,
             kIOHIDProductIDKey as String: 0x9450] as CFDictionary
        )
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, chromecastHIDDeviceMatched, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, chromecastHIDDeviceRemoved, context)
        // Match VID/PID without a primary usage filter: Jieli's primary page is Keyboard.
        // Accept descriptor-decoded values and a descriptor-gated raw Consumer report fallback.
        IOHIDManagerRegisterInputValueCallback(manager, chromecastHIDInputValue, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        hidManager = manager
        log("CHROMECAST PUBLIC HID phase=manager_open result=\(result == kIOReturnSuccess ? "ok" : "failed") code=\(result)")
    }

    private func stopHID() {
        cancelPressedControls(reason: "hid_stopped")
        for device in hidDevices {
            if let context = hidReportContexts[ObjectIdentifier(device)] {
                IOHIDDeviceRegisterInputReportCallback(device, context.buffer, 64, nil, nil)
            }
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        let hadDevices = !hidDevices.isEmpty
        hidDevices.removeAll()
        hidInputObserved = false
        valueTrackers.removeAll()
        hidReportContexts.removeAll()
        if let manager = hidManager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        hidManager = nil
        if nativeInputPrepared {
            nativeInputPrepared = false
            restoreNativeInput?()
        }
        if hadDevices { onHIDPresenceChange?(false) }
    }

    fileprivate func hidDeviceMatched(_ device: IOHIDDevice) {
        guard running, hidDevices.isEmpty,
              (IOHIDDeviceGetProperty(device, kIOHIDManufacturerKey as CFString) as? String)?
                .lowercased() == "zhuhai_jieli" else { return }
        let productID = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue
        let wasEmpty = hidDevices.isEmpty
        hidDevices.append(device)
        log(
            "CHROMECAST PUBLIC HID phase=device_matched product=0x"
                + String(productID ?? 0, radix: 16) + " devices=\(hidDevices.count)"
        )
        valueTrackers[ObjectIdentifier(device)] = ChromecastPublicHIDValueTracker()
        // This Jieli descriptor has a direct 16-bit Consumer usage report (ID 2).
        // Array-index descriptors from original Google hardware must not use this parser.
        let descriptor = IOHIDDeviceGetProperty(device, kIOHIDReportDescriptorKey as CFString) as? Data
        if descriptor?.range(of: Data([0x95, 0x01, 0x75, 0x10, 0x81, 0x00])) != nil {
            let context = ChromecastPublicHIDReportContext(owner: self, device: device)
            hidReportContexts[ObjectIdentifier(device)] = context
            IOHIDDeviceRegisterInputReportCallback(device, context.buffer, 64, { context, result, _, _, reportID, report, length in
                guard result == kIOReturnSuccess, let context, length > 0, length <= 64 else { return }
                let state = Unmanaged<ChromecastPublicHIDReportContext>.fromOpaque(context).takeUnretainedValue()
                state.owner?.hidReport(device: state.device, reportID: reportID, data: Data(bytes: report, count: length))
            }, Unmanaged.passUnretained(context).toOpaque())
        }
        if wasEmpty { onHIDPresenceChange?(isHIDRemotePresent) }
        if mappingEnabled { prepareNativeInputIfNeeded() }
    }

    fileprivate func hidDeviceRemoved(_ device: IOHIDDevice) {
        guard let index = hidDevices.firstIndex(where: { $0 === device }) else { return }
        cancelPressedControls(reason: "device_removed")
        if let context = hidReportContexts[ObjectIdentifier(device)] {
            IOHIDDeviceRegisterInputReportCallback(device, context.buffer, 64, nil, nil)
        }
        hidReportContexts.removeValue(forKey: ObjectIdentifier(device))
        valueTrackers.removeValue(forKey: ObjectIdentifier(device))
        hidDevices.remove(at: index)
        log("CHROMECAST PUBLIC HID phase=device_removed devices=\(hidDevices.count)")
        if hidDevices.isEmpty {
            cancelPressedControls(reason: "device_removed")
            if nativeInputPrepared {
                nativeInputPrepared = false
                restoreNativeInput?()
            }
            onHIDPresenceChange?(false)
        }
    }

    private func prepareNativeInputIfNeeded() {
        guard mappingEnabled, !hidDevices.isEmpty, !nativeInputPrepared else { return }
        nativeInputPrepared = prepareNativeInput?(ChromecastPublicProtocol.nativeInputSources) ?? false
        onHIDPresenceChange?(isHIDRemotePresent)
        log("CHROMECAST PUBLIC HID native_input=\(nativeInputPrepared ? "neutralized" : "not_verified")")
        startControlsIfReady()
    }

    fileprivate func hidInputValue(device: IOHIDDevice, usagePage: UInt32, usage: UInt32, value: Int) {
        guard running, !controls.isReady,
              hidDevices.contains(where: { $0 === device }) else { return }
        prepareNativeInputIfNeeded()
        guard mappingEnabled, nativeInputPrepared else { return }
        let id = ObjectIdentifier(device)
        let edges = valueTrackers[id]?.handle(usagePage: usagePage, usage: usage, value: value) ?? []
        if edges.isEmpty, UInt64(usagePage) == ChromecastPublicProtocol.consumerUsagePage,
           usage <= UInt32(UInt16.max), ChromecastPublicProtocol.usageToControl[UInt16(usage)] == nil,
           value != 0, loggedUnmappedUsages.insert(usage).inserted {
            // 只记 usage 编码，不含用户内容或设备身份；用于发现表外按键。
            log("CHROMECAST PUBLIC HID control phase=ignored reason=unmapped_usage usage=0x\(String(usage, radix: 16))")
        }
        if !edges.isEmpty { hidInputObserved = true }
        for edge in edges {
            emitControl(edge.usage, phase: edge.phase)
        }
    }

    fileprivate func hidReport(device: IOHIDDevice, reportID: UInt32, data: Data) {
        guard running, !controls.isReady, mappingEnabled,
              hidDevices.contains(where: { $0 === device }),
              let usage = ChromecastPublicProtocol.directConsumerUsage(reportID: reportID, data: data) else { return }
        prepareNativeInputIfNeeded()
        guard nativeInputPrepared else { return }
        let id = ObjectIdentifier(device)
        let old = valueTrackers[id]?.pressedUsages ?? []
        for previous in old where previous != usage {
            hidInputValue(device: device, usagePage: 0x0C, usage: UInt32(previous), value: 0)
        }
        if usage != 0 { hidInputValue(device: device, usagePage: 0x0C, usage: UInt32(usage), value: 1) }
    }

    private func emitControl(_ usage: UInt16, phase: ChromecastRemoteControlPhase, reason: String? = nil) {
        guard let control = ChromecastPublicProtocol.usageToControl[usage] else { return }
        controlSequence &+= 1
        onControlEvent?(ChromecastRemoteControlEvent(
            control: control,
            phase: phase,
            sequence: controlSequence,
            cancellationReason: reason
        ))
    }

    private func cancelPressedControls(reason: String) {
        var cancelled: UInt16?
        for key in Array(valueTrackers.keys) {
            if let usage = valueTrackers[key]?.cancelAll() { cancelled = usage }
        }
        guard let usage = cancelled else { return }
        // 宿主收到 cancelled 会整体复位按键状态，发一次即可。
        emitControl(usage, phase: .cancelled, reason: reason)
    }

    private func log(_ message: String) {
        onLog?(message)
    }
}

// MARK: - CoreBluetooth

extension ChromecastPublicRemoteDriver: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard running else { return }
        log("CHROMECAST PUBLIC BLE central_state=\(central.state.rawValue)")
        switch central.state {
        case .poweredOn:
            beginDiscovery(reason: "powered_on")
        case .unauthorized:
            endVoiceIfNeeded(reason: .cancelled("bluetooth_unauthorized"))
            resetPeripheral()
            if running { status = .unauthorized }
        default:
            handleLinkLost(reason: "bluetooth_unavailable")
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard running, self.peripheral == nil else { return }
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        guard ChromecastPublicProtocol.isChromecastRemoteName(advertisedName ?? peripheral.name) else { return }
        // 遥控器在广播 = 处于配对模式。此时连上去会和「系统设置 → 蓝牙」抢同一条连接，
        // 导致系统配对失败，且未绑定的连接约 30 秒后会被遥控器断开（2026-11-06 真机日志）。
        // 只记录，等系统配对完成后从「系统已连接」路径接管。
        guard !loggedAdvertisingRemote else { return }
        loggedAdvertisingRemote = true
        log("CHROMECAST PUBLIC BLE source=scan result=advertising_not_adopted hint=pair_in_system_settings")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard running, peripheral === self.peripheral else { return }
        status = .connecting
        log("CHROMECAST PUBLIC BLE phase=connected discovering=atvv")
        peripheral.discoverServices([Self.serviceUUID, Self.disUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard running, peripheral === self.peripheral else { return }
        log("CHROMECAST PUBLIC BLE phase=connect_failed error=\(error.map { String(describing: type(of: $0)) } ?? "none")")
        handleLinkLost(reason: "connect_failed")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard running, peripheral === self.peripheral else { return }
        log("CHROMECAST PUBLIC BLE phase=disconnected")
        handleLinkLost(reason: "disconnected")
    }
}

extension ChromecastPublicRemoteDriver: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard running, peripheral === self.peripheral else { return }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            // 只有通用服务、没有 ATVV：这支遥控器没有语音服务（兼容款批次差异），语音不可用。
            log("CHROMECAST PUBLIC ATVV phase=missing services=\(peripheral.services?.count ?? 0)")
            status = .unsupported(reason: "no_atvv_service")
            return
        }
        guard let dis = peripheral.services?.first(where: { $0.uuid == Self.disUUID }) else {
            status = .unsupported(reason: "device_identity_missing")
            return
        }
        peripheral.discoverCharacteristics([Self.modelUUID, Self.manufacturerUUID, Self.serialUUID], for: dis)
        peripheral.discoverCharacteristics([Self.transmitUUID, Self.audioUUID, Self.controlUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard running, peripheral === self.peripheral else { return }
        guard error == nil else { handleLinkLost(reason: "characteristic_discovery_failed"); return }
        if service.uuid == Self.disUUID {
            for characteristic in service.characteristics ?? [] { peripheral.readValue(for: characteristic) }
            return
        }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case Self.transmitUUID: transmit = characteristic
            case Self.audioUUID: audio = characteristic
            case Self.controlUUID: control = characteristic
            default: break
            }
        }
        guard transmit != nil, audio != nil, control != nil else {
            log("CHROMECAST PUBLIC ATVV phase=missing_characteristics")
            status = .unsupported(reason: "no_atvv_characteristics")
            return
        }
        subscribeIfReady(peripheral)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard running, peripheral === self.peripheral else { return }
        if let error {
            log("CHROMECAST PUBLIC ATVV notify=failed error=\(String(describing: type(of: error)))")
            return
        }
        guard admitted, !capsSent, audio?.isNotifying == true, control?.isNotifying == true else { return }
        capsSent = true
        sendCapabilities(peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard running, peripheral === self.peripheral, error == nil, let data = characteristic.value else { return }
        switch characteristic.uuid {
        case Self.serialUUID:
            guard (8...64).contains(data.count), data.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return }
            identitySerial = data
            serialCharacteristic = characteristic
            startControlsIfReady()
        case Self.modelUUID, Self.manufacturerUUID:
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
            if characteristic.uuid == Self.modelUUID { modelNumber = text } else { manufacturer = text }
            guard modelNumber != nil, manufacturer != nil, !admitted else { return }
            guard Self.admits(manufacturer: manufacturer, model: modelNumber) else {
                rejected.insert(peripheral.identifier)
                central?.cancelPeripheralConnection(peripheral)
                handleLinkLost(reason: "device_identity_mismatch")
                return
            }
            admitted = true
            subscribeIfReady(peripheral)
        case Self.controlUUID: handleControlNotification(data)
        case Self.audioUUID: handleAudioNotification(data)
        default: break
        }
    }
}

private final class ChromecastPublicHIDReportContext {
    weak var owner: ChromecastPublicRemoteDriver?
    let device: IOHIDDevice
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)

    init(owner: ChromecastPublicRemoteDriver, device: IOHIDDevice) {
        self.owner = owner
        self.device = device
    }

    deinit { buffer.deallocate() }
}

// MARK: - IOKit C 回调

private func chromecastHIDDeviceMatched(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    device: IOHIDDevice
) {
    guard let context else { return }
    Unmanaged<ChromecastPublicRemoteDriver>.fromOpaque(context).takeUnretainedValue().hidDeviceMatched(device)
}

private func chromecastHIDDeviceRemoved(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    device: IOHIDDevice
) {
    guard let context else { return }
    Unmanaged<ChromecastPublicRemoteDriver>.fromOpaque(context).takeUnretainedValue().hidDeviceRemoved(device)
}

private func chromecastHIDInputValue(
    context: UnsafeMutableRawPointer?,
    result: IOReturn,
    sender: UnsafeMutableRawPointer?,
    value: IOHIDValue
) {
    guard let context else { return }
    guard result == kIOReturnSuccess else { return }
    let element = IOHIDValueGetElement(value)
    Unmanaged<ChromecastPublicRemoteDriver>.fromOpaque(context).takeUnretainedValue().hidInputValue(
        device: IOHIDElementGetDevice(element),
        usagePage: IOHIDElementGetUsagePage(element),
        usage: IOHIDElementGetUsage(element),
        value: IOHIDValueGetIntegerValue(value)
    )
}

#endif
