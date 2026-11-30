#if SAYALL_PUBLIC_CHROMECAST
import Foundation

/// Deterministic ATVV session policy. Transport timers execute the returned actions;
/// the policy never delays the initial voice edge or interprets a double click.
struct ChromecastPublicVoiceArbiter {
    enum Action: Equatable {
        case startRecognition
        case sustain
        case stopRecognition(ChromecastVoiceEndReason)
        case drain(ChromecastVoiceEndReason)
        case reopen
        case write(Data)
        case resync(predictor: Int, stepIndex: Int)
    }

    var mode: ChromecastVoiceMode = .toggle
    private(set) var recognitionOpen = false
    private(set) var streamID: UInt8?
    private(set) var awaitingOpen = false
    private(set) var draining: ChromecastVoiceEndReason?
    private var physicalStream = false
    private var closingGesture = false
    var needsExtend: Bool { recognitionOpen && draining == nil && streamID != nil }

    mutating func handleControl(_ data: Data) -> [Action] {
        let bytes = Array(data)
        guard let opcode = bytes.first else { return [] }
        switch opcode {
        case 0x04:
            guard bytes.count >= 4, bytes[2] == 0x02 else { return [] }
            let reason = bytes[1]
            let id = bytes[3]
            guard reason == 0x00 || reason == 0x03 else { return [] }
            if reason == 0x00 {
                if recognitionOpen, draining == nil, !physicalStream, streamID == id { return [] }
                guard recognitionOpen, awaitingOpen, draining == nil else {
                    return [.write(Data([0x0D, id]))]
                }
                streamID = id
                awaitingOpen = false
                physicalStream = false
                return [.resync(predictor: 0, stepIndex: 0), .sustain]
            }
            // Some firmware stops its host-requested stream before reporting the next
            // physical press. That press must still turn toggle recording off.
            if mode == .toggle, draining == .cancelled("remote_stream_ended") {
                streamID = id
                physicalStream = true
                closingGesture = true
                draining = .toggleSecondTap
                return [.write(Data([0x0D, id])), .drain(.toggleSecondTap)]
            }
            // A new physical START is the only boundary which can end a pending tail early.
            if physicalStream && streamID == id { return [] }
            var actions: [Action] = []
            if let pending = draining {
                draining = nil
                recognitionOpen = false
                actions.append(.stopRecognition(pending))
            }
            physicalStream = true
            streamID = id
            awaitingOpen = false
            if recognitionOpen && mode == .toggle {
                closingGesture = true
                draining = .toggleSecondTap
                return actions + [.write(Data([0x0D, id])), .drain(.toggleSecondTap)]
            }
            closingGesture = false
            if !recognitionOpen {
                recognitionOpen = true
                actions.append(.startRecognition)
            }
            return actions
        case 0x00:
            guard let id = streamID else { return [] }
            streamID = nil
            let wasPhysical = physicalStream
            physicalStream = false
            guard recognitionOpen, draining == nil else { return [] }
            if wasPhysical && mode == .toggle && !closingGesture {
                // Close the exact HTT stream before asking firmware for a sustained one.
                awaitingOpen = true
                return [.write(Data([0x0D, id])), .reopen]
            }
            if wasPhysical && mode == .hold {
                draining = .holdRelease
                return [.write(Data([0x0D, id])), .drain(.holdRelease)]
            }
            draining = .cancelled("remote_stream_ended")
            return [.drain(.cancelled("remote_stream_ended"))]
        case 0x08:
            guard !recognitionOpen else { return [] }
            recognitionOpen = true
            awaitingOpen = true
            return [.startRecognition, .write(Data([0x0C, 0x00]))]
        case 0x0A:
            guard recognitionOpen, bytes.count >= 7, bytes[6] <= 88 else { return [] }
            let predictor = Int(Int16(bitPattern: UInt16(bytes[4]) << 8 | UInt16(bytes[5])))
            return [.resync(predictor: predictor, stepIndex: Int(bytes[6]))]
        default: return []
        }
    }

    mutating func completeDrain() -> [Action] {
        guard let reason = draining else { return [] }
        draining = nil
        recognitionOpen = false
        streamID = nil
        physicalStream = false
        awaitingOpen = false
        closingGesture = false
        return [.stopRecognition(reason)]
    }

    mutating func hostEnded() -> [Action] {
        let close = streamID.map { Action.write(Data([0x0D, $0])) }
        recognitionOpen = false
        streamID = nil
        physicalStream = false
        awaitingOpen = false
        closingGesture = false
        draining = nil
        return close.map { [$0] } ?? []
    }

    var extendCommand: Data? { needsExtend ? streamID.map { Data([0x0E, $0]) } : nil }
}
#endif
