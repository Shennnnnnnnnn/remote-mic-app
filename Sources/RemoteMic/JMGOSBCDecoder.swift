import Foundation

/// Pure-Swift Bluetooth A2DP Standard SBC decoder (Bluetooth SIG A2DP Spec §12).
///
/// Designed primarily for JMGO Controller's 16 kHz mono SBC voice stream
/// (`0x9C 0x31 0x0E`, 16 blocks, 8 subbands, loudness allocation, bitpool 14,
/// 36 bytes / 128 PCM samples per frame), while also supporting general mono/stereo
/// 4- and 8-subband SBC frames for testability and firmware resilience.
final class JMGOSBCDecoder {
    struct FrameHeader: Equatable {
        static let syncword: UInt8 = 0x9C

        let sampleRate: Int
        let frequencyIndex: Int
        let blocks: Int
        let channelMode: Int
        let channels: Int
        let allocationMethod: Int
        let subbands: Int
        let bitpool: Int
        let crc: UInt8
        let frameLength: Int

        var samplesPerChannel: Int { blocks * subbands }
    }

    // Bluetooth A2DP Spec Table 12.16: Loudness offsets for 4 subbands [frequency][subband].
    private static let loudnessOffset4: [[Int]] = [
        [-1, 0, 0, 0],
        [-2, 0, 0, 1],
        [-2, 0, 0, 1],
        [-2, 0, 0, 1],
    ]

    // Bluetooth A2DP Spec Table 12.17: Loudness offsets for 8 subbands [frequency][subband].
    private static let loudnessOffset8: [[Int]] = [
        [-2, 0, 0, 0, 0, 0, 0, 1],
        [-3, 0, 0, 0, 0, 0, 1, 2],
        [-4, 0, 0, 0, 0, 0, 1, 2],
        [-4, 0, 0, 0, 0, 0, 1, 2],
    ]

    // Bluetooth A2DP Spec Table 12.18: Synthesis window prototype coefficients (4 subbands, 40 entries).
    private static let proto4: [Double] = [
        0.00000000e+00, 5.36548976e-04, 1.49188357e-03, 2.73370904e-03,
        3.83720193e-03, 3.89205149e-03, 1.86581691e-03, -3.06012286e-03,
        1.09137620e-02, 2.04385087e-02, 2.88757392e-02, 3.21939290e-02,
        2.58767811e-02, 6.13245186e-03, -2.88217274e-02, -7.76463494e-02,
        1.35593274e-01, 1.94987841e-01, 2.46636662e-01, 2.81828203e-01,
        2.94315332e-01, 2.81828203e-01, 2.46636662e-01, 1.94987841e-01,
        -1.35593274e-01, -7.76463494e-02, -2.88217274e-02, 6.13245186e-03,
        2.58767811e-02, 3.21939290e-02, 2.88757392e-02, 2.04385087e-02,
        -1.09137620e-02, -3.06012286e-03, 1.86581691e-03, 3.89205149e-03,
        3.83720193e-03, 2.73370904e-03, 1.49188357e-03, 5.36548976e-04,
    ]

    // Bluetooth A2DP Spec Table 12.19: Synthesis window prototype coefficients (8 subbands, 80 entries).
    private static let proto8: [Double] = [
        0.00000000e+00, 1.56575398e-04, 3.43256425e-04, 5.54620202e-04,
        8.23919506e-04, 1.13992507e-03, 1.47640169e-03, 1.78371725e-03,
        2.01182542e-03, 2.10371989e-03, 1.99454554e-03, 1.61656283e-03,
        9.02154502e-04, -1.78805361e-04, -1.64973098e-03, -3.49717454e-03,
        5.65949473e-03, 8.02941163e-03, 1.04584443e-02, 1.27472335e-02,
        1.46525263e-02, 1.59045603e-02, 1.62208471e-02, 1.53184106e-02,
        1.29371806e-02, 8.85757540e-03, 2.92408442e-03, -4.91578024e-03,
        -1.46404076e-02, -2.61098752e-02, -3.90751381e-02, -5.31873032e-02,
        6.79989431e-02, 8.29847578e-02, 9.75753918e-02, 1.11196689e-01,
        1.23264548e-01, 1.33264415e-01, 1.40753505e-01, 1.45389847e-01,
        1.46955068e-01, 1.45389847e-01, 1.40753505e-01, 1.33264415e-01,
        1.23264548e-01, 1.11196689e-01, 9.75753918e-02, 8.29847578e-02,
        -6.79989431e-02, -5.31873032e-02, -3.90751381e-02, -2.61098752e-02,
        -1.46404076e-02, -4.91578024e-03, 2.92408442e-03, 8.85757540e-03,
        1.29371806e-02, 1.53184106e-02, 1.62208471e-02, 1.59045603e-02,
        1.46525263e-02, 1.27472335e-02, 1.04584443e-02, 8.02941163e-03,
        -5.65949473e-03, -3.49717454e-03, -1.64973098e-03, -1.78805361e-04,
        9.02154502e-04, 1.61656283e-03, 1.99454554e-03, 2.10371989e-03,
        2.01182542e-03, 1.78371725e-03, 1.47640169e-03, 1.13992507e-03,
        8.23919506e-04, 5.54620202e-04, 3.43256425e-04, 1.56575398e-04,
    ]

    private static let synthesisMatrix4: [[Double]] = makeSynthesisMatrix(subbands: 4)
    private static let synthesisMatrix8: [[Double]] = makeSynthesisMatrix(subbands: 8)

    private static let crcTable: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt8(i)
            for _ in 0..<8 {
                if (crc & 0x80) != 0 {
                    crc = (crc << 1) ^ 0x1D
                } else {
                    crc <<= 1
                }
            }
            table[i] = crc
        }
        return table
    }()

    private var synthesisV: [[Double]] = [
        [Double](repeating: 0, count: 160),
        [Double](repeating: 0, count: 160),
    ]

    init() {}

    func reset() {
        for ch in 0..<2 {
            for i in 0..<synthesisV[ch].count {
                synthesisV[ch][i] = 0
            }
        }
    }

    static func parseHeader(_ data: Data, at offset: Int = 0) -> FrameHeader? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        let b0 = data[data.startIndex + offset]
        guard b0 == FrameHeader.syncword else { return nil }
        let b1 = data[data.startIndex + offset + 1]
        let b2 = data[data.startIndex + offset + 2]
        let b3 = data[data.startIndex + offset + 3]

        let freqIdx = Int((b1 >> 6) & 0x03)
        let sampleRates = [16_000, 32_000, 44_100, 48_000]
        let sampleRate = sampleRates[freqIdx]
        let blocks = 4 * (Int((b1 >> 4) & 0x03) + 1)
        let channelMode = Int((b1 >> 2) & 0x03)
        let channels = channelMode == 0 ? 1 : 2
        let allocationMethod = Int((b1 >> 1) & 0x01)
        let subbands = (b1 & 0x01) == 0 ? 4 : 8
        let bitpool = Int(b2)

        guard bitpool >= 2 else { return nil }
        let maxBitpool: Int
        switch channelMode {
        case 0, 1:
            maxBitpool = 16 * subbands
        default:
            maxBitpool = 32 * subbands
        }
        guard bitpool <= maxBitpool else { return nil }

        let frameLength: Int
        if channelMode == 0 || channelMode == 1 {
            frameLength = 4 + (4 * subbands * channels) / 8 + (blocks * channels * bitpool + 7) / 8
        } else {
            let join = channelMode == 3 ? subbands : 0
            frameLength = 4 + (4 * subbands * channels) / 8 + (join + blocks * bitpool + 7) / 8
        }

        return FrameHeader(
            sampleRate: sampleRate,
            frequencyIndex: freqIdx,
            blocks: blocks,
            channelMode: channelMode,
            channels: channels,
            allocationMethod: allocationMethod,
            subbands: subbands,
            bitpool: bitpool,
            crc: b3,
            frameLength: frameLength
        )
    }

    static func validateCRC(_ data: Data, at offset: Int = 0, header: FrameHeader) -> Bool {
        guard offset >= 0, offset + header.frameLength <= data.count else { return false }
        let crcBitCount = 16 + (header.channelMode == 3 ? header.subbands : 0)
            + 4 * header.channels * header.subbands
        let fullBytes = (crcBitCount - 16) / 8
        let remBits = (crcBitCount - 16) % 8
        let base = data.startIndex + offset
        guard offset + 4 + fullBytes + (remBits > 0 ? 1 : 0) <= data.count else { return false }

        var crc: UInt8 = 0x0F
        crc = crcTable[Int(crc ^ data[base + 1])]
        crc = crcTable[Int(crc ^ data[base + 2])]
        for i in 0..<fullBytes {
            crc = crcTable[Int(crc ^ data[base + 4 + i])]
        }
        if remBits > 0 {
            let lastByte = data[base + 4 + fullBytes]
            for bit in 0..<remBits {
                let inBit = (lastByte >> (7 - bit)) & 0x01
                let msb = (crc >> 7) & 0x01
                crc <<= 1
                if (msb ^ inBit) != 0 {
                    crc ^= 0x1D
                }
            }
        }
        return crc == header.crc
    }

    /// Decode a single SBC frame into mono 16-bit PCM samples.
    /// Stereo/dual frames are averaged to mono so callers receive a uniform 16 kHz mono stream.
    func decodeFrame(_ frame: Data, verifyCRC: Bool = true) -> [Int16]? {
        guard let header = Self.parseHeader(frame, at: 0),
              frame.count >= header.frameLength else {
            return nil
        }
        if verifyCRC, !Self.validateCRC(frame, at: 0, header: header) {
            return nil
        }

        let subbands = header.subbands
        let blocks = header.blocks
        let channels = header.channels
        let base = frame.startIndex
        var bitPos = 32 // Skip 4-byte header

        @inline(__always)
        func readBits(_ count: Int) -> Int {
            var value = 0
            for _ in 0..<count {
                let byteIndex = base + (bitPos >> 3)
                let shift = 7 - (bitPos & 7)
                value = (value << 1) | Int((frame[byteIndex] >> shift) & 1)
                bitPos += 1
            }
            return value
        }

        var join = [Int](repeating: 0, count: subbands)
        if header.channelMode == 3 {
            for sb in 0..<(subbands - 1) {
                join[sb] = readBits(1)
            }
            _ = readBits(1) // RFA bit
        }

        var scaleFactors = [[Int]](
            repeating: [Int](repeating: 0, count: subbands),
            count: channels
        )
        for ch in 0..<channels {
            for sb in 0..<subbands {
                scaleFactors[ch][sb] = readBits(4)
            }
        }

        let bits = computeBitAllocation(header: header, scaleFactors: scaleFactors)

        var sbSamples = [[[Double]]](
            repeating: [[Double]](
                repeating: [Double](repeating: 0, count: subbands),
                count: channels
            ),
            count: blocks
        )

        for blk in 0..<blocks {
            for ch in 0..<channels {
                for sb in 0..<subbands {
                    let nbits = bits[ch][sb]
                    guard nbits > 0 else {
                        sbSamples[blk][ch][sb] = 0
                        continue
                    }
                    let raw = readBits(nbits)
                    let levels = Double((1 << nbits) - 1)
                    let scale = Double(1 << (scaleFactors[ch][sb] + 1))
                    sbSamples[blk][ch][sb] = scale * (((Double(raw) * 2.0 + 1.0) / levels) - 1.0)
                }
            }
            if header.channelMode == 3 {
                for sb in 0..<(subbands - 1) where join[sb] != 0 {
                    let left = sbSamples[blk][0][sb] + sbSamples[blk][1][sb]
                    let right = sbSamples[blk][0][sb] - sbSamples[blk][1][sb]
                    sbSamples[blk][0][sb] = left
                    sbSamples[blk][1][sb] = right
                }
            }
        }

        var pcm = [Int16]()
        pcm.reserveCapacity(blocks * subbands)
        var channelBlockOut = [[Double]](
            repeating: [Double](repeating: 0, count: subbands),
            count: channels
        )

        for blk in 0..<blocks {
            for ch in 0..<channels {
                synthesizeBlock(
                    channel: ch,
                    subbands: subbands,
                    input: sbSamples[blk][ch],
                    output: &channelBlockOut[ch]
                )
            }
            if channels == 1 {
                for i in 0..<subbands {
                    pcm.append(Self.clampToInt16(channelBlockOut[0][i]))
                }
            } else {
                for i in 0..<subbands {
                    let mono = 0.5 * (channelBlockOut[0][i] + channelBlockOut[1][i])
                    pcm.append(Self.clampToInt16(mono))
                }
            }
        }

        return pcm
    }

    /// Decode a packet containing one or more concatenated SBC frames (e.g. JMGO's 72-byte = 2×36-byte packet).
    func decodePacket(_ data: Data, verifyCRC: Bool = true) -> [Int16] {
        var offset = 0
        var output = [Int16]()
        while offset + 4 <= data.count {
            guard let header = Self.parseHeader(data, at: offset),
                  offset + header.frameLength <= data.count else {
                break
            }
            let slice = data.subdata(in: offset..<(offset + header.frameLength))
            if let decoded = decodeFrame(slice, verifyCRC: verifyCRC) {
                output.append(contentsOf: decoded)
            }
            offset += header.frameLength
        }
        return output
    }

    private func computeBitAllocation(
        header: FrameHeader,
        scaleFactors: [[Int]]
    ) -> [[Int]] {
        let subbands = header.subbands
        let channels = header.channels
        var bits = [[Int]](
            repeating: [Int](repeating: 0, count: subbands),
            count: channels
        )
        let offsets = subbands == 4
            ? Self.loudnessOffset4[header.frequencyIndex]
            : Self.loudnessOffset8[header.frequencyIndex]

        if header.channelMode == 0 || header.channelMode == 1 {
            for ch in 0..<channels {
                var bitneed = [Int](repeating: 0, count: subbands)
                var maxBitneed = 0
                for sb in 0..<subbands {
                    let bn: Int
                    if header.allocationMethod == 1 {
                        bn = scaleFactors[ch][sb]
                    } else if scaleFactors[ch][sb] == 0 {
                        bn = -5
                    } else {
                        let loudness = scaleFactors[ch][sb] - offsets[sb]
                        bn = loudness > 0 ? (loudness >> 1) : loudness
                    }
                    bitneed[sb] = bn
                    if bn > maxBitneed { maxBitneed = bn }
                }

                var bitcount = 0
                var slicecount = 0
                var bitslice = maxBitneed + 1
                repeat {
                    bitslice -= 1
                    bitcount += slicecount
                    slicecount = 0
                    for sb in 0..<subbands {
                        if bitneed[sb] > bitslice + 1 && bitneed[sb] < bitslice + 16 {
                            slicecount += 1
                        } else if bitneed[sb] == bitslice + 1 {
                            slicecount += 2
                        }
                    }
                } while bitcount + slicecount < header.bitpool

                if bitcount + slicecount == header.bitpool {
                    bitcount += slicecount
                    bitslice -= 1
                }

                for sb in 0..<subbands {
                    if bitneed[sb] < bitslice + 2 {
                        bits[ch][sb] = 0
                    } else {
                        bits[ch][sb] = min(bitneed[sb] - bitslice, 16)
                    }
                }

                var sb = 0
                while bitcount < header.bitpool && sb < subbands {
                    if bits[ch][sb] >= 2 && bits[ch][sb] < 16 {
                        bits[ch][sb] += 1
                        bitcount += 1
                    } else if bitneed[sb] == bitslice + 1 && header.bitpool > bitcount + 1 {
                        bits[ch][sb] = 2
                        bitcount += 2
                    }
                    sb += 1
                }

                sb = 0
                while bitcount < header.bitpool && sb < subbands {
                    if bits[ch][sb] < 16 {
                        bits[ch][sb] += 1
                        bitcount += 1
                    }
                    sb += 1
                }
            }
        } else {
            var bitneed = [[Int]](
                repeating: [Int](repeating: 0, count: subbands),
                count: 2
            )
            var maxBitneed = 0
            for ch in 0..<2 {
                for sb in 0..<subbands {
                    let bn: Int
                    if header.allocationMethod == 1 {
                        bn = scaleFactors[ch][sb]
                    } else if scaleFactors[ch][sb] == 0 {
                        bn = -5
                    } else {
                        let loudness = scaleFactors[ch][sb] - offsets[sb]
                        bn = loudness > 0 ? (loudness >> 1) : loudness
                    }
                    bitneed[ch][sb] = bn
                    if bn > maxBitneed { maxBitneed = bn }
                }
            }

            var bitcount = 0
            var slicecount = 0
            var bitslice = maxBitneed + 1
            repeat {
                bitslice -= 1
                bitcount += slicecount
                slicecount = 0
                for ch in 0..<2 {
                    for sb in 0..<subbands {
                        if bitneed[ch][sb] > bitslice + 1 && bitneed[ch][sb] < bitslice + 16 {
                            slicecount += 1
                        } else if bitneed[ch][sb] == bitslice + 1 {
                            slicecount += 2
                        }
                    }
                }
            } while bitcount + slicecount < header.bitpool

            if bitcount + slicecount == header.bitpool {
                bitcount += slicecount
                bitslice -= 1
            }

            for ch in 0..<2 {
                for sb in 0..<subbands {
                    if bitneed[ch][sb] < bitslice + 2 {
                        bits[ch][sb] = 0
                    } else {
                        bits[ch][sb] = min(bitneed[ch][sb] - bitslice, 16)
                    }
                }
            }

            var sb = 0
            while bitcount < header.bitpool && sb < subbands {
                for ch in 0..<2 where bitcount < header.bitpool {
                    if bits[ch][sb] >= 2 && bits[ch][sb] < 16 {
                        bits[ch][sb] += 1
                        bitcount += 1
                    } else if bitneed[ch][sb] == bitslice + 1 && header.bitpool > bitcount + 1 {
                        bits[ch][sb] = 2
                        bitcount += 2
                    }
                }
                sb += 1
            }

            sb = 0
            while bitcount < header.bitpool && sb < subbands {
                for ch in 0..<2 where bitcount < header.bitpool {
                    if bits[ch][sb] < 16 {
                        bits[ch][sb] += 1
                        bitcount += 1
                    }
                }
                sb += 1
            }
        }

        return bits
    }

    private func synthesizeBlock(
        channel: Int,
        subbands: Int,
        input: [Double],
        output: inout [Double]
    ) {
        let vLen = 20 * subbands
        let step = 2 * subbands
        for i in stride(from: vLen - 1, through: step, by: -1) {
            synthesisV[channel][i] = synthesisV[channel][i - step]
        }

        let matrix = subbands == 4 ? Self.synthesisMatrix4 : Self.synthesisMatrix8
        for k in 0..<step {
            var sum = 0.0
            let row = matrix[k]
            for i in 0..<subbands {
                sum += row[i] * input[i]
            }
            synthesisV[channel][k] = sum
        }

        let proto = subbands == 4 ? Self.proto4 : Self.proto8
        let gain = -Double(subbands)
        var u = [Double](repeating: 0, count: 10 * subbands)
        for i in 0..<5 {
            for j in 0..<subbands {
                u[i * 2 * subbands + j] = synthesisV[channel][i * 4 * subbands + j]
                u[(i * 2 + 1) * subbands + j] = synthesisV[channel][(i * 4 + 3) * subbands + j]
            }
        }

        var w = [Double](repeating: 0, count: 10 * subbands)
        for i in 0..<(10 * subbands) {
            w[i] = u[i] * proto[i] * gain
        }

        for j in 0..<subbands {
            var sample = 0.0
            for k in 0..<10 {
                sample += w[j + subbands * k]
            }
            output[j] = sample
        }
    }

    private static func makeSynthesisMatrix(subbands: Int) -> [[Double]] {
        let rows = 2 * subbands
        let halfSubbands = Double(subbands) / 2.0
        let invSubbands = Double.pi / Double(subbands)
        return (0..<rows).map { k in
            (0..<subbands).map { i in
                cos((Double(i) + 0.5) * (Double(k) + halfSubbands) * invSubbands)
            }
        }
    }

    @inline(__always)
    private static func clampToInt16(_ value: Double) -> Int16 {
        let rounded = value.rounded()
        if rounded >= 32767.0 { return Int16.max }
        if rounded <= -32768.0 { return Int16.min }
        return Int16(rounded)
    }
}

struct JMGOXPCVoiceParserStatistics: Equatable {
    var xpcBlobsSeen = 0
    var normalizedRawACLPackets = 0
    var ignoredXPCBlobs = 0
    var packetLoggerRecordsSeen = 0
    var inboundACLPacketsSeen = 0
    var completedATTValues = 0
    var validSBCPackets = 0
    var streamsLocked = 0
    var sbcFramesEmitted = 0
}

/// In-memory parser for JMGO Controller BLE HOGP SBC voice notifications received via
/// macOS's `BTPacketLogger` XPC stream.
///
/// Never logs or persists raw packet bytes or device addresses. Locks onto an ATT
/// `(connectionHandle, attributeHandle)` stream once valid 16 kHz mono SBC frames are
/// observed, immediately emitting packets with zero multi-packet buffering delay on the
/// first voice word once validated (valid CRC-8 on every 36-byte SBC frame inside the
/// 72-byte ATT notification already makes false positives statistically impossible:
/// 2 × 8-bit syncword + 2 × 16-bit config + 2 × 8-bit CRC-8 = 64 bits of structure).
struct JMGOXPCVoiceParser {
    private struct Source: Hashable {
        let connectionHandle: UInt16
        let attributeHandle: UInt16
    }

    private struct ATTValue {
        let connectionHandle: UInt16
        let attributeHandle: UInt16
        let value: Data
    }

    private struct InflightPDU {
        let expectedLength: Int
        var bytes: Data
    }

    private var recordBuffer = Data()
    private var inflight: [UInt16: InflightPDU] = [:]
    private var lockedSource: Source?
    private(set) var statistics = JMGOXPCVoiceParserStatistics()

    init() {}

    mutating func ingestXPCPacket(_ blob: Data) -> [Data] {
        statistics.xpcBlobsSeen += 1
        if Self.isCompletePacketLoggerRecord(blob) {
            return ingestPacketLoggerBytes(blob)
        }
        guard let acl = Self.normalizeInboundACL(blob) else {
            statistics.ignoredXPCBlobs += 1
            return []
        }
        statistics.normalizedRawACLPackets += 1
        return ingestPacketLoggerBytes(Self.packetLoggerRecord(forInboundACL: acl))
    }

    mutating func reset() {
        recordBuffer.removeAll(keepingCapacity: true)
        inflight.removeAll(keepingCapacity: true)
        lockedSource = nil
        statistics = JMGOXPCVoiceParserStatistics()
    }

    /// Extract validated 16 kHz mono SBC frames from a single ATT notification value.
    static func extractValidatedSBCFrames(from value: Data) -> [Data]? {
        guard value.count >= 36 else { return nil }
        var offset = 0
        var frames: [Data] = []
        while offset < value.count {
            guard let header = JMGOSBCDecoder.parseHeader(value, at: offset),
                  header.sampleRate == 16_000,
                  header.channels == 1,
                  offset + header.frameLength <= value.count,
                  JMGOSBCDecoder.validateCRC(value, at: offset, header: header) else {
                return nil
            }
            frames.append(value.subdata(in: offset..<(offset + header.frameLength)))
            offset += header.frameLength
        }
        return frames.isEmpty ? nil : frames
    }

    private mutating func ingestPacketLoggerBytes(_ bytes: Data) -> [Data] {
        recordBuffer.append(bytes)
        var output: [Data] = []
        while recordBuffer.count >= 4 {
            let bodyLength = Int(Self.bigEndianUInt32(recordBuffer, at: 0))
            guard bodyLength >= 9, bodyLength <= 1_048_576 else {
                recordBuffer.removeAll(keepingCapacity: true)
                inflight.removeAll(keepingCapacity: true)
                return output
            }
            let recordLength = bodyLength + 4
            guard recordBuffer.count >= recordLength else { break }
            let record = Data(recordBuffer.prefix(recordLength))
            recordBuffer = Data(recordBuffer.dropFirst(recordLength))
            statistics.packetLoggerRecordsSeen += 1
            guard record[12] == 0x03 else { continue }
            statistics.inboundACLPacketsSeen += 1
            let payload = Data(record.dropFirst(13))
            for value in consumeACL(payload) {
                output.append(contentsOf: classify(value))
            }
        }
        return output
    }

    private mutating func consumeACL(_ packet: Data) -> [ATTValue] {
        guard packet.count >= 4 else { return [] }
        let handleField = Self.littleEndianUInt16(packet, at: 0)
        let handle = handleField & 0x0FFF
        let boundary = UInt8((handleField >> 12) & 0x03)
        let declaredLength = Int(Self.littleEndianUInt16(packet, at: 2))
        guard declaredLength == packet.count - 4 else {
            inflight.removeValue(forKey: handle)
            return []
        }
        let aclData = Data(packet.dropFirst(4))
        switch boundary {
        case 0b00, 0b10, 0b11:
            guard aclData.count >= 4 else { return [] }
            let l2capLength = Int(Self.littleEndianUInt16(aclData, at: 0))
            let cid = Self.littleEndianUInt16(aclData, at: 2)
            guard cid == 0x0004, l2capLength <= 512 else {
                inflight.removeValue(forKey: handle)
                return []
            }
            let initial = Data(aclData.dropFirst(4))
            guard initial.count <= l2capLength else { return [] }
            if initial.count == l2capLength {
                return completeATT(handle: handle, pdu: initial)
            }
            inflight[handle] = InflightPDU(expectedLength: l2capLength, bytes: initial)
            return []
        case 0b01:
            guard var pdu = inflight.removeValue(forKey: handle),
                  pdu.bytes.count + aclData.count <= pdu.expectedLength else { return [] }
            pdu.bytes.append(aclData)
            if pdu.bytes.count == pdu.expectedLength {
                return completeATT(handle: handle, pdu: pdu.bytes)
            }
            inflight[handle] = pdu
            return []
        default:
            return []
        }
    }

    private mutating func completeATT(handle: UInt16, pdu: Data) -> [ATTValue] {
        guard pdu.count >= 3, pdu[0] == 0x1B || pdu[0] == 0x1D else { return [] }
        statistics.completedATTValues += 1
        return [ATTValue(
            connectionHandle: handle,
            attributeHandle: Self.littleEndianUInt16(pdu, at: 1),
            value: Data(pdu.dropFirst(3))
        )]
    }

    private mutating func classify(_ input: ATTValue) -> [Data] {
        let source = Source(
            connectionHandle: input.connectionHandle,
            attributeHandle: input.attributeHandle
        )
        guard let frames = Self.extractValidatedSBCFrames(from: input.value) else {
            if lockedSource == source {
                lockedSource = nil
            }
            return []
        }
        statistics.validSBCPackets += 1
        if lockedSource == nil {
            lockedSource = source
            statistics.streamsLocked += 1
        }
        guard lockedSource == source else { return [] }
        statistics.sbcFramesEmitted += frames.count
        return frames
    }

    private static func normalizeInboundACL(_ blob: Data) -> Data? {
        if blob.first == 0x03 {
            let acl = Data(blob.dropFirst())
            if isStructurallyValidACL(acl) { return acl }
        }
        if blob.count >= 9, blob[8] == 0x03 {
            let acl = Data(blob.dropFirst(9))
            if isStructurallyValidACL(acl) { return acl }
        }
        if blob.first == 0x02 {
            let acl = Data(blob.dropFirst())
            if isStructurallyValidATTACL(acl) { return acl }
        }
        if isStructurallyValidATTACL(blob) { return blob }
        return nil
    }

    private static func isStructurallyValidACL(_ packet: Data) -> Bool {
        packet.count >= 4 && Int(littleEndianUInt16(packet, at: 2)) == packet.count - 4
    }

    private static func isStructurallyValidATTACL(_ packet: Data) -> Bool {
        guard packet.count >= 11, isStructurallyValidACL(packet) else { return false }
        let boundary = UInt8((littleEndianUInt16(packet, at: 0) >> 12) & 0x03)
        guard boundary == 0b00 || boundary == 0b10 || boundary == 0b11 else { return false }
        let aclLength = Int(littleEndianUInt16(packet, at: 2))
        let l2capLength = Int(littleEndianUInt16(packet, at: 4))
        return littleEndianUInt16(packet, at: 6) == 0x0004
            && l2capLength == aclLength - 4
            && l2capLength >= 3
            && (packet[8] == 0x1B || packet[8] == 0x1D)
    }

    private static func isCompletePacketLoggerRecord(_ data: Data) -> Bool {
        guard data.count >= 13 else { return false }
        let bodyLength = Int(bigEndianUInt32(data, at: 0))
        return bodyLength >= 9 && bodyLength <= Int.max - 4 && bodyLength + 4 == data.count
    }

    private static func packetLoggerRecord(forInboundACL acl: Data) -> Data {
        let bodyLength = UInt32(9 + acl.count)
        var record = Data(capacity: 13 + acl.count)
        record.append(UInt8((bodyLength >> 24) & 0xFF))
        record.append(UInt8((bodyLength >> 16) & 0xFF))
        record.append(UInt8((bodyLength >> 8) & 0xFF))
        record.append(UInt8(bodyLength & 0xFF))
        record.append(contentsOf: [UInt8](repeating: 0, count: 8))
        record.append(0x03)
        record.append(acl)
        return record
    }

    private static func bigEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[data.startIndex + offset]) << 24)
            | (UInt32(data[data.startIndex + offset + 1]) << 16)
            | (UInt32(data[data.startIndex + offset + 2]) << 8)
            | UInt32(data[data.startIndex + offset + 3])
    }

    private static func littleEndianUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[data.startIndex + offset]) | (UInt16(data[data.startIndex + offset + 1]) << 8)
    }
}
