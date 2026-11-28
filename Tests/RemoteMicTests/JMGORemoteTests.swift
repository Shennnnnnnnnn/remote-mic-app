import Foundation
import Testing
@testable import RemoteMic

struct JMGORemoteTests {
    // Real captured 72-byte JMGO Controller BLE HOGP SBC voice packet (2 × 36-byte frames,
    // 16 kHz mono, 16 blocks, 8 subbands, loudness, bitpool 14, verified against ffmpeg).
    private static let sample72ByteSBCPacketHex =
        "9C310EDA643435337B95CD16B55E456355E558C562D57C564157495A556564641939AE12" +
        "9C310ED3543333435845D254325555555555555555555555555555555555555555555555"

    // Exact silence-pattern 36-byte SBC frame captured at start of JMGO mic stream (CRC 0xA9).
    private static let sample36ByteSBCFrameHex =
        "9C310EA90000000055555555555555555555555555555555555555555555555555555555"

    private static func dataFromHex(_ hex: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hex.count / 2)
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            bytes.append(UInt8(hex[idx..<next], radix: 16)!)
            idx = next
        }
        return Data(bytes)
    }

    @Test func consumerReportParsesAll13JMGOControls() {
        let cases: [(UInt16, JMGORemoteControl)] = [
            (0x00C4, .power),
            (0x00C0, .voice),
            (0x0042, .up),
            (0x0043, .down),
            (0x0044, .left),
            (0x0045, .right),
            (0x0084, .ok),
            (0x0224, .back),
            (0x00C3, .home),
            (0x00C2, .apps),
            (0x00E9, .volumeUp),
            (0x00EA, .volumeDown),
            (0x0040, .menu),
        ]
        #expect(cases.count == JMGORemoteControl.allCases.count)
        for (usage, expected) in cases {
            let report: [UInt8] = [0x02, UInt8(usage & 0xFF), UInt8(usage >> 8), 0x00, 0x00, 0x00]
            let parsed = JMGORemoteControl.parseConsumerReport(reportID: 0x02, bytes: report)
            #expect(parsed == [expected])
        }

        // Release report produces empty set
        #expect(
            JMGORemoteControl.parseConsumerReport(reportID: 0x02, bytes: [0x02, 0, 0, 0, 0, 0]) == []
        )
        // Simultaneous two-key chord
        #expect(
            JMGORemoteControl.parseConsumerReport(
                reportID: 0x02,
                bytes: [0x02, 0x42, 0x00, 0xE9, 0x00, 0x00]
            ) == [.up, .volumeUp]
        )
        // Non-consumer report ID is ignored
        #expect(
            JMGORemoteControl.parseConsumerReport(reportID: 0x01, bytes: [0x01, 0, 0, 0, 0, 0]) == nil
        )
    }

    @Test func edgeTrackerDeduplicatesDoubleVoiceReleaseAndIsolatesDevices() {
        var tracker = JMGOControlEdgeTracker()
        let devA = RemoteHardwareDeviceIdentity(adapterID: "jmgo_remote", instanceID: "jmgo-a")
        let devB = RemoteHardwareDeviceIdentity(adapterID: "jmgo_remote", instanceID: "jmgo-b")

        let pressA = tracker.consume(controls: [.voice], for: devA, timestampUptime: 1.0)
        #expect(pressA.count == 1)
        #expect(pressA[0].control == .voice && pressA[0].phase == .began)

        // Duplicate down is ignored
        #expect(tracker.consume(controls: [.voice], for: devA, timestampUptime: 1.05).isEmpty)

        // Independent second device pressing Up does not disturb devA voice
        let pressB = tracker.consume(controls: [.up], for: devB, timestampUptime: 1.1)
        #expect(pressB.count == 1 && pressB[0].control == .up && pressB[0].phase == .began)

        // First release emits .ended; second duplicate release (observed on JMGO hardware) is a no-op
        let rel1 = tracker.consume(controls: [], for: devA, timestampUptime: 2.0)
        #expect(rel1.count == 1 && rel1[0].control == .voice && rel1[0].phase == .ended)
        let rel2 = tracker.consume(controls: [], for: devA, timestampUptime: 2.13)
        #expect(rel2.isEmpty)

        // Cancel on devB only cancels devB
        let cancelled = tracker.cancel(device: devB, reason: "device_removed", timestampUptime: 2.5)
        #expect(cancelled.count == 1)
        #expect(cancelled[0].control == .up)
        #expect(cancelled[0].phase == .cancelled)
        #expect(cancelled[0].cancellationReason == "device_removed")
    }

    @Test func deviceMatchAndPrivacyPreservingFingerprint() {
        #expect(JMGORemoteDeviceMatch.accepts(vendorID: 0x0508, productID: 0x0111, primaryUsagePage: 0x0C))
        #expect(JMGORemoteDeviceMatch.accepts(vendorID: 0x0508, productID: 0x0111, primaryUsagePage: 0x01))
        #expect(!JMGORemoteDeviceMatch.accepts(vendorID: 0x2717, productID: 0x32B8, primaryUsagePage: 0x0C))
        #expect(!JMGORemoteDeviceMatch.accepts(vendorID: 0x0508, productID: 0x0111, primaryUsagePage: 0xFF12))

        let rawSerial = "kw202103271330test"
        let fp = JMGORemoteDeviceMatch.fingerprint(
            serialNumber: rawSerial,
            physicalUniqueID: "00:E0:4C:E7:FB:AD",
            locationID: 12345
        )
        #expect(fp.hasPrefix("jmgo-"))
        #expect(!fp.contains("00:E0:4C"))
        #expect(!fp.contains(rawSerial))
    }

    @Test func bleVoiceControlSignalParsing() {
        let startPayload = Data([0x07, 0xFC, 0x06, 0x9A, 0x44, 0xCF, 0xE5, 0x11, 0xD0])
        let stopPayload = Data([0x07, 0xFC, 0x07, 0x9A, 0x44, 0xCF, 0xE5, 0x11, 0xD0])
        #expect(JMGOBLEVoiceControlSignal.parse(startPayload) == .voiceStart)
        #expect(JMGOBLEVoiceControlSignal.parse(stopPayload) == .voiceStop)
        #expect(JMGOBLEVoiceControlSignal.parse(Data([0x01, 0x02, 0x03])) == nil)
    }

    @Test func sbcDecoderParsesValidatesAndDecodesJMGOFrames() {
        let frame = Self.dataFromHex(Self.sample36ByteSBCFrameHex)
        let header = JMGOSBCDecoder.parseHeader(frame)
        #expect(header?.sampleRate == 16_000)
        #expect(header?.blocks == 16)
        #expect(header?.channels == 1)
        #expect(header?.subbands == 8)
        #expect(header?.bitpool == 14)
        #expect(header?.frameLength == 36)
        #expect(header.map { JMGOSBCDecoder.validateCRC(frame, header: $0) } == true)

        // Corrupt CRC must fail validation
        var bad = frame
        bad[3] ^= 0xFF
        let badHeader = JMGOSBCDecoder.parseHeader(bad)
        #expect(badHeader.map { JMGOSBCDecoder.validateCRC(bad, header: $0) } == false)

        let decoder = JMGOSBCDecoder()
        let pcmSingle = decoder.decodeFrame(frame, verifyCRC: true)
        #expect(pcmSingle?.count == 128)

        // Two concatenated real frames (72 bytes) -> 256 samples (16 ms at 16 kHz)
        let twoFramePacket = Self.dataFromHex(
            String(Self.sample72ByteSBCPacketHex.prefix(72)) + Self.sample36ByteSBCFrameHex
        )
        #expect(twoFramePacket.count == 72)
        let pcmPacket = decoder.decodePacket(twoFramePacket, verifyCRC: true)
        #expect(pcmPacket.count == 256)
        #expect(pcmPacket.contains(where: { $0 != 0 }))
    }

    @Test func xpcVoiceParserReassemblesFragmentedATTAndLocksImmediateFirstPacket() {
        let sbcPayload = Self.dataFromHex(
            String(Self.sample72ByteSBCPacketHex.prefix(72)) + Self.sample36ByteSBCFrameHex
        )
        // Build an ATT Notification PDU: opcode 0x1B, attr handle 0x002B (LE), 72-byte value
        var attPDU = Data([0x1B, 0x2B, 0x00])
        attPDU.append(sbcPayload)
        // L2CAP header: length (75 LE), CID 0x0004 (LE)
        var l2cap = Data([UInt8(attPDU.count & 0xFF), UInt8(attPDU.count >> 8), 0x04, 0x00])
        l2cap.append(attPDU)

        // Split L2CAP across two BLE ACL fragments (matching real 27-byte / 52-byte BLE LL split)
        let part1 = Data(l2cap.prefix(27))
        let part2 = Data(l2cap.dropFirst(27))

        func makeACLRecord(connHandle: UInt16, boundary: UInt16, payload: Data) -> Data {
            let hf = (connHandle & 0x0FFF) | ((boundary & 0x03) << 12)
            var acl = Data([
                UInt8(hf & 0xFF), UInt8(hf >> 8),
                UInt8(payload.count & 0xFF), UInt8(payload.count >> 8),
            ])
            acl.append(payload)
            let bodyLen = UInt32(9 + acl.count)
            var rec = Data([
                UInt8((bodyLen >> 24) & 0xFF),
                UInt8((bodyLen >> 16) & 0xFF),
                UInt8((bodyLen >> 8) & 0xFF),
                UInt8(bodyLen & 0xFF),
            ])
            rec.append(contentsOf: [UInt8](repeating: 0, count: 8))
            rec.append(0x03) // Inbound ACL
            rec.append(acl)
            return rec
        }

        var parser = JMGOXPCVoiceParser()
        // Non-SBC key notification on attr 0x0023 must be ignored
        let keyPDU = Data([0x1B, 0x23, 0x00, 0xC0, 0x00, 0x00, 0x00, 0x00])
        var keyL2CAP = Data([UInt8(keyPDU.count), 0x00, 0x04, 0x00])
        keyL2CAP.append(keyPDU)
        #expect(parser.ingestXPCPacket(makeACLRecord(connHandle: 0x005B, boundary: 0b10, payload: keyL2CAP)).isEmpty)

        // First fragment buffers without emitting yet
        #expect(parser.ingestXPCPacket(makeACLRecord(connHandle: 0x005B, boundary: 0b10, payload: part1)).isEmpty)
        // Continuation fragment completes ATT notification and immediately emits 2 SBC frames!
        let frames = parser.ingestXPCPacket(makeACLRecord(connHandle: 0x005B, boundary: 0b01, payload: part2))
        #expect(frames.count == 2)
        #expect(frames.allSatisfy { $0.count == 36 })
        #expect(parser.statistics.streamsLocked == 1)
        #expect(parser.statistics.sbcFramesEmitted == 2)
    }

    @Test func modelButtonsLayoutAndProfileRegistrationInvariants() {
        #expect(XiaomiRemoteModel.jmgoController.isJMGORemote)
        #expect(!XiaomiRemoteModel.jmgoController.usesPrivateAdapter)
        #expect(XiaomiRemoteModel.jmgoController.usesDedicatedAdapter)
        #expect(XiaomiRemoteModel.jmgoController.stableHardwareModelID == "jmgo-controller")

        // Xiaomi layout invariant must stay untouched
        #expect(RemoteButton.xiaomiCases.count == 12)
        #expect(!RemoteButton.xiaomiCases.contains(.apps))

        // JMGO layout covers exact 12 physical ordinary buttons
        #expect(RemoteButton.jmgoCases.count == 12)
        #expect(RemoteButton.jmgoCases.contains(.apps))
        #expect(!RemoteButton.jmgoCases.contains(.tv))
        #expect(RemoteMappingLayout.jmgoButtonPlacements.count == 12)
        #expect(
            Set(RemoteMappingLayout.jmgoButtonPlacements.map(\.button))
                == Set(RemoteButton.jmgoCases)
        )

        let suite = "JMGORemoteTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        let id1 = settings.registerJMGORemote(fingerprint: "jmgo-deadbeef00001111")
        let id2 = settings.registerJMGORemote(fingerprint: "jmgo-deadbeef00001111")
        #expect(id1 == id2)
        #expect(settings.remoteDeviceProfiles.filter { $0.model == .jmgoController }.count == 1)
    }
}
