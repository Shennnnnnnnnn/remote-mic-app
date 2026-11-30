#if SAYALL_PUBLIC_CHROMECAST
import Foundation
import Testing
@testable import RemoteMic

@Suite("Public Jieli Chromecast adapter")
struct ChromecastPublicDriverTests {
    private let physical = Data([0x04, 0x03, 0x02, 0x37])
    private let stop = Data([0x00])

    @Test @MainActor func physicalRemoteOKRoutesThroughTheSharedMouseInterceptor() {
        for isChromecast in [true, false] {
            let name = "remote.mouse.route." + UUID().uuidString
            let defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            let settings = AppSettings(defaults: defaults)
            settings.completeOnboarding()
            settings.chromecastEnabled = true
            settings.customMappingEnabled = true
            settings.mouseClickOnOKEnabled = true
            let profileID = isChromecast ? settings.registerChromecastRemote()
                : settings.registerJMGORemote(fingerprint: "jmgo-mouse-route")
            settings.selectRemoteProfile(profileID)
            settings.setAction(.disabled, for: .ok)
            var time: TimeInterval = 100
            var clicks = 0
            let mouse = MouseClickOnOKController(
                isEnabled: { settings.mouseClickOnOKEnabled },
                lastSuccessfulMoveAt: { 99 }, now: { time },
                postClick: { clicks += 1; return true }, logger: { _ in }
            )
            let model = BridgeAppModel(settings: settings, mouseClickOnOKController: mouse)
            func pressAndRelease() {
                if isChromecast {
                    model.handleChromecastControlEvent(.init(control: .select, phase: .began, sequence: 1, cancellationReason: nil))
                    model.handleChromecastControlEvent(.init(control: .select, phase: .ended, sequence: 2, cancellationReason: nil))
                } else {
                    let identity = RemoteHardwareDeviceIdentity(adapterID: "jmgo", instanceID: "jmgo-mouse-route")
                    model.handleJMGOControlEvent(.init(device: identity, control: .ok, phase: .began,
                        timestampUptime: time, cancellationReason: nil))
                    model.handleJMGOControlEvent(.init(device: identity, control: .ok, phase: .ended,
                        timestampUptime: time, cancellationReason: nil))
                }
            }
            pressAndRelease()
            #expect(clicks == 1)
            time = 105
            pressAndRelease()
            #expect(clicks == 1)
            settings.mouseClickOnOKEnabled = false
            time = 100
            pressAndRelease()
            #expect(clicks == 1)
        }
    }

    @Test @MainActor func onboardingChromecastStatusDoesNotReadXiaomiSuppressionFailure() {
        let name = "chromecast.status.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = BridgeAppModel(settings: AppSettings(defaults: defaults))
        #expect(model.onboardingButtonStatus(for: .chromecastRemote).key == "button_mapping.status.system_managed")
        #expect(model.onboardingButtonStatus(for: .xiaomiRemote).key == model.hidStatus.key)
    }

    @Test func disabledMappingStillDeliversCancellationToReleaseHeldKeys() {
        #expect(ChromecastPublicRemoteDriver.shouldDeliverControl(phase: .cancelled,
            running: false, mappingEnabled: false, nativeInputPrepared: false))
        #expect(!ChromecastPublicRemoteDriver.shouldDeliverControl(phase: .began,
            running: true, mappingEnabled: false, nativeInputPrepared: true))
        #expect(!ChromecastPublicRemoteDriver.shouldDeliverControl(phase: .began,
            running: true, mappingEnabled: true, nativeInputPrepared: false))
        #expect(ChromecastPublicRemoteDriver.shouldDeliverControl(phase: .began,
            running: true, mappingEnabled: true, nativeInputPrepared: true))
    }

    @Test func combinedBuildRetainsBothRemoteSources() {
        let sources = OnboardingBuildCapabilities.availableControlSources
        #expect(sources.contains(.jmgoRemote))
        #expect(sources.contains(.chromecastRemote))
        let cards = OnboardingPhysicalRemoteCard.ordered(availableSources: sources)
        #expect(cards.contains(.jmgo))
        #expect(cards.contains(.chromecast))
    }

    @Test @MainActor func disabledChromecastInputCannotSatisfyJMGOOnboarding() {
        let name = "chromecast.isolation.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        settings.setOnboardingStep(.remote)
        settings.setOnboardingControlSource(.jmgoRemote)
        settings.customMappingEnabled = false
        settings.chromecastEnabled = true
        let model = BridgeAppModel(settings: settings)
        let profiles = settings.remoteDeviceProfiles.map(\.id)
        model.handleChromecastControlEvent(.init(control: .up, phase: .began,
            sequence: 1, cancellationReason: nil))
        #expect(settings.remoteDeviceProfiles.map(\.id) == profiles)
        #expect(model.lastRemoteButtonPress == nil)
    }

    @Test func identityRequiresBothDISFields() {
        #expect(ChromecastPublicRemoteDriver.admits(manufacturer: "zhuhai_jieli", model: "hid_mouse"))
        #expect(!ChromecastPublicRemoteDriver.admits(manufacturer: "Google Inc.", model: "A0"))
        #expect(!ChromecastPublicRemoteDriver.admits(manufacturer: nil, model: "hid_mouse"))
        #expect(!ChromecastPublicRemoteDriver.admits(manufacturer: "Xiaomi", model: "hid_mouse"))
    }

    @Test func negotiated247ByteFrameDecodesEverySampleIncludingTail() throws {
        let caps = try #require(ATVVCapabilities.parse(Data([0x0B, 1, 0, 2, 3, 0, 247, 1, 0])))
        #expect(caps.frameSize == 247)
        var accumulator = FrameAccumulator()
        #expect(accumulator.append(Data(repeating: 0, count: 120), frameSize: caps.frameSize).isEmpty)
        let frames = accumulator.append(Data(repeating: 0, count: 130), frameSize: caps.frameSize)
        let decoder = IMAADPCMDecoder()
        #expect(frames.count == 1)
        #expect(decoder.decode(frames[0]).count == 494)
        #expect(decoder.decode(accumulator.pending).count == 6)
    }

    @Test func physicalHoldStartsImmediatelyAndDrainsBeforeStop() {
        var voice = ChromecastPublicVoiceArbiter()
        voice.mode = .hold
        #expect(voice.handleControl(physical) == [.startRecognition])
        #expect(voice.handleControl(physical).isEmpty)
        #expect(voice.extendCommand == Data([0x0E, 0x37]))
        #expect(voice.handleControl(stop) == [.write(Data([0x0D, 0x37])), .drain(.holdRelease)])
        #expect(voice.recognitionOpen)
        #expect(voice.completeDrain() == [.stopRecognition(.holdRelease)])
        #expect(!voice.recognitionOpen)
        #expect(voice.completeDrain().isEmpty)
    }

    @Test func toggleClosesExactPhysicalStreamAndOnlyThenRequestsSustain() {
        var voice = ChromecastPublicVoiceArbiter()
        #expect(voice.handleControl(physical) == [.startRecognition])
        #expect(voice.handleControl(stop) == [.write(Data([0x0D, 0x37])), .reopen])
        #expect(voice.awaitingOpen)
        #expect(voice.handleControl(Data([0x04, 0x00, 0x02, 0x51])) == [.resync(predictor: 0, stepIndex: 0), .sustain])
        #expect(voice.extendCommand == Data([0x0E, 0x51]))
        #expect(voice.handleControl(Data([0x04, 3, 2, 0x52])) == [.write(Data([0x0D, 0x52])), .drain(.toggleSecondTap)])
        #expect(voice.completeDrain() == [.stopRecognition(.toggleSecondTap)])
    }

    @Test func stopBeforeSecondPhysicalStartStillEndsToggle() {
        var voice = ChromecastPublicVoiceArbiter()
        _ = voice.handleControl(physical)
        _ = voice.handleControl(stop)
        _ = voice.handleControl(Data([4, 0, 2, 0x51]))
        #expect(voice.handleControl(stop) == [.drain(.cancelled("remote_stream_ended"))])
        #expect(voice.handleControl(Data([4, 3, 2, 0x52])) == [.write(Data([0x0D, 0x52])), .drain(.toggleSecondTap)])
        #expect(voice.completeDrain() == [.stopRecognition(.toggleSecondTap)])
    }

    @Test func fastSecondTapIsNeverDebounced() {
        var voice = ChromecastPublicVoiceArbiter()
        _ = voice.handleControl(physical)
        _ = voice.handleControl(stop)
        #expect(voice.handleControl(Data([0x04, 3, 2, 0x38])) == [.write(Data([0x0D, 0x38])), .drain(.toggleSecondTap)])
        #expect(!voice.awaitingOpen)
    }

    @Test func newPhysicalSessionCompletesPreviousTailBeforeBeginning() {
        var voice = ChromecastPublicVoiceArbiter()
        voice.mode = .hold
        _ = voice.handleControl(physical)
        _ = voice.handleControl(stop)
        #expect(voice.handleControl(Data([4, 3, 2, 0x38])) == [.stopRecognition(.holdRelease), .startRecognition])
        #expect(voice.recognitionOpen)
    }

    @Test func cancellationRejectsLateHostStartAndDoesNotPoisonNextPhysicalSession() {
        var voice = ChromecastPublicVoiceArbiter()
        _ = voice.handleControl(physical)
        #expect(voice.hostEnded() == [.write(Data([0x0D, 0x37]))])
        #expect(voice.handleControl(Data([4, 0, 2, 0x38])) == [.write(Data([0x0D, 0x38]))])
        #expect(voice.handleControl(stop).isEmpty)
        #expect(voice.handleControl(Data([4, 3, 2, 0x39])) == [.startRecognition])
    }

    @Test func repeatedHostStartDoesNotCloseCurrentStream() {
        var voice = ChromecastPublicVoiceArbiter()
        _ = voice.handleControl(physical)
        _ = voice.handleControl(stop)
        let hostStart = Data([4, 0, 2, 0x51])
        _ = voice.handleControl(hostStart)
        #expect(voice.handleControl(hostStart).isEmpty)
        #expect(voice.extendCommand == Data([0x0E, 0x51]))
    }

    @Test func completedToggleCanRestartEvenIfFirmwareReusesStreamID() {
        var voice = ChromecastPublicVoiceArbiter()
        _ = voice.handleControl(physical)
        _ = voice.handleControl(stop)
        _ = voice.handleControl(physical)
        _ = voice.completeDrain()
        #expect(voice.handleControl(physical) == [.startRecognition])
    }

    @Test func malformedAndUnsupportedControlFramesCannotOpenVoice() {
        var voice = ChromecastPublicVoiceArbiter()
        for frame in [Data(), Data([4]), Data([4, 3, 1, 1]), Data([4, 9, 2, 1]), Data([0x0A, 0])] {
            #expect(voice.handleControl(frame).isEmpty)
        }
        #expect(!voice.recognitionOpen)
    }

    @Test func syncPreservesSignedPredictorAndRejectsInvalidStepIndex() {
        var voice = ChromecastPublicVoiceArbiter()
        _ = voice.handleControl(physical)
        #expect(voice.handleControl(Data([0x0A, 2, 0, 0, 0xFF, 0xFE, 88])) == [.resync(predictor: -2, stepIndex: 88)])
        #expect(voice.handleControl(Data([0x0A, 2, 0, 0, 0, 0, 89])).isEmpty)
    }

    @Test func rawConsumerReportsHandleOptionalReportIDAndRelease() {
        #expect(ChromecastPublicProtocol.directConsumerUsage(reportID: 2, data: Data([2, 0x42, 0])) == 0x42)
        #expect(ChromecastPublicProtocol.directConsumerUsage(reportID: 2, data: Data([0x24, 2])) == 0x224)
        #expect(ChromecastPublicProtocol.directConsumerUsage(reportID: 2, data: Data([0, 0])) == 0)
        #expect(ChromecastPublicProtocol.directConsumerUsage(reportID: 1, data: Data([0, 0])) == nil)
        #expect(ChromecastPublicProtocol.directConsumerUsage(reportID: 2, data: Data([0])) == nil)
    }

    @Test func allFourteenControlsHaveUniqueUsagesAndNativeSuppression() {
        #expect(Set(ChromecastPublicProtocol.usageToControl.values) == Set(ChromecastRemoteControl.allCases))
        #expect(ChromecastPublicProtocol.nativeInputSources.count == 15)
    }

    @Test func keyTrackersDeduplicateAndKeepDevicesIndependent() {
        var first = ChromecastPublicHIDValueTracker()
        var second = ChromecastPublicHIDValueTracker()
        #expect(first.handle(usagePage: 12, usage: 0x42, value: 1).count == 1)
        #expect(first.handle(usagePage: 12, usage: 0x42, value: 1).isEmpty)
        #expect(second.handle(usagePage: 12, usage: 0x42, value: 0).isEmpty)
        #expect(first.handle(usagePage: 7, usage: 0x42, value: 1).isEmpty)
        #expect(first.cancelAll() == 0x42)
        #expect(first.handle(usagePage: 12, usage: 0x42, value: 0).isEmpty)
    }
}
#endif
