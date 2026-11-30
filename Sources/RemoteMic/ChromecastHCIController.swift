#if SAYALL_PUBLIC_CHROMECAST
import AppleRemotePacketLogger
import Foundation

/// Bounded in-memory packet reader. DIS serial matching binds exactly one admitted
/// BLE connection; other devices' packets are neither routed nor logged.
final class ChromecastHCIController {
    enum State: Equatable { case stopped, configurationRequired, preparing, ready, failed }
    var onState: ((State) -> Void)?
    var onControl: ((ChromecastRemoteControl, ChromecastRemoteControlPhase) -> Void)?
    var requestIdentityRead: (() -> Void)?
    var onLog: ((String) -> Void)?
    private let queue = DispatchQueue(label: "sayall.chromecast.hci", qos: .userInitiated)
    private var client: AppleRemotePacketLoggerClient?
    private var parser = ChromecastHCIParser()
    private var generation = 0
    private var running = false
    private(set) var isReady = false
    private var heldControls = Set<ChromecastRemoteControl>()

    private func setState(_ state: State) {
        isReady = state == .ready
        onState?(state)
    }

    func start(serial: Data) {
        guard !running else { return }
        running = true
        generation &+= 1
        let attempt = generation
        queue.async { [weak self] in self?.parser.identify(serial: serial) }
        setState(.preparing)
        beginPackets(attempt: attempt)
    }

    private func beginPackets(attempt: Int) {
        let client = AppleRemotePacketLoggerClient(
            stateQueue: queue, callbackQueue: .main,
            allowsPacketAsAuthorization: true,
            onPacket: { [weak self] packet in
                guard let self else { return }
                let bound = self.parser.isBound
                let edges = self.parser.consume(packet)
                let stillBound = self.parser.isBound
                let becameBound = !bound && stillBound
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.running, self.generation == attempt else { return }
                    if becameBound {
                        self.onLog?("CHROMECAST HCI identity=bound")
                        self.setState(.ready)
                    }
                    if bound && !stillBound { self.setState(.preparing) }
                    for edge in edges {
                        if edge.down { self.heldControls.insert(edge.control) } else { self.heldControls.remove(edge.control) }
                        self.onControl?(edge.control, edge.cancelled ? .cancelled : edge.down ? .began : .ended)
                    }
                }
            },
            onEvent: { [weak self] event in
                guard let self, self.running, self.generation == attempt else { return }
                switch event {
                case .connecting, .authorizing: break
                case .requiresAuthorization:
                    self.stop()
                    self.setState(.configurationRequired)
                case .authorized:
                    self.requestIdentityRead?()
                case .profileRequired:
                    self.stop()
                    self.setState(.configurationRequired)
                case .failed(let failure):
                    self.fail(reason: failure.diagnosticCode)
                case .stopped: self.fail(reason: "packet_stream_stopped")
                }
            }
        )
        self.client = client
        client.start()
    }

    private func fail(reason: String) {
        stop()
        onLog?("CHROMECAST HCI phase=failed reason=\(reason)")
        setState(.failed)
    }

    func stop() {
        guard running else { return }
        running = false
        for control in heldControls { onControl?(control, .cancelled) }
        heldControls.removeAll()
        generation &+= 1
        let oldClient = client
        client = nil
        oldClient?.stop()
        queue.async { [weak self] in
            self?.parser.reset()
        }
        setState(.stopped)
    }
}
#endif
