import Foundation
import Testing
@testable import Swift2RTCCore
@testable import Swift2RTCOnvif

struct SpeakerLevelTests {
    enum Camera { case media1, media2, noOutput, refusesSet, noRange, unreachable }

    final class Fake: LanHTTPTransport {
        let camera: Camera
        private(set) var bodies: [String] = []
        private(set) var urls: [String] = []

        init(_ camera: Camera) { self.camera = camera }

        func send(_ request: LanRequest) async throws -> LanResponse {
            let text = String(decoding: request.body, as: UTF8.self)
            bodies.append(text)
            urls.append(request.url)
            if camera == .unreachable { throw URLError(.cannotConnectToHost) }
            func ok(_ body: String) -> LanResponse { OnvifFixtures.soap(200, OnvifFixtures.envelope(body)) }
            let fault = OnvifFixtures.soap(400, FakeOnvifCamera.fault("ter:ActionNotSupported", "Not supported"))
            if text.contains("GetSystemDateAndTime") { return OnvifFixtures.soap(200, FakeOnvifCamera.systemDateAndTime) }
            if text.contains("GetServices") {
                return ok("<tds:GetServicesResponse><tds:Service><tds:Namespace>http://www.onvif.org/ver20/media/wsdl</tds:Namespace>"
                    + "<tds:XAddr>http://10.0.0.9/onvif/media2</tds:XAddr></tds:Service></tds:GetServicesResponse>")
            }
            let media2 = text.contains("tr2:")
            if text.contains("GetAudioOutputConfigurationOptions") {
                return camera == .noRange ? fault : ok("<r><tt:OutputLevelRange><tt:Min>10</tt:Min><tt:Max>20</tt:Max></tt:OutputLevelRange></r>")
            }
            if text.contains("GetAudioOutputConfigurations") {
                if camera == .noOutput || (camera == .media2 && !media2) { return fault }
                return ok("<trt:GetAudioOutputConfigurationsResponse><trt:Configurations token=\"AO<1\"><tt:Name>Out</tt:Name><tt:UseCount>2</tt:UseCount>"
                    .replacingOccurrences(of: "AO<1", with: "AO1")
                    + "<tt:OutputToken>O1</tt:OutputToken><tt:SendPrimacy>www.onvif.org/ver20/HalfDuplex/Auto</tt:SendPrimacy>"
                    + "<tt:OutputLevel>3</tt:OutputLevel></trt:Configurations></trt:GetAudioOutputConfigurationsResponse>")
            }
            if camera == .refusesSet { return fault }
            return ok("<trt:SetAudioOutputConfigurationResponse />")
        }
    }

    private func level(_ fake: Fake) -> OnvifSpeakerLevel {
        let client = OnvifClient(transport: fake, deviceURL: "http://192.168.1.64/onvif/device_service", credentials: nil)
        return OnvifSpeakerLevel(client: client, mediaURL: "http://192.168.1.64/onvif/media_service")
    }

    @Test func setsTheFractionOfTheCamerasRangeKeepingEveryOtherField() async {
        let fake = Fake(.media1)
        let speaker = level(fake)
        #expect(await speaker.set(0.5))
        let set = fake.bodies.last!
        #expect(set.contains("<tt:OutputLevel>15</tt:OutputLevel>"))
        #expect(set.contains("<tt:Name>Out</tt:Name><tt:UseCount>2</tt:UseCount><tt:OutputToken>O1</tt:OutputToken>"))
        #expect(set.contains("<tt:SendPrimacy>www.onvif.org/ver20/HalfDuplex/Auto</tt:SendPrimacy>"))
        #expect(set.contains("<trt:ForcePersistence>true</trt:ForcePersistence>"))
        // Found once
        let calls = fake.bodies.count
        #expect(await speaker.set(2))
        #expect(fake.bodies.count == calls + 1)
        #expect(fake.bodies.last!.contains("<tt:OutputLevel>20</tt:OutputLevel>"))
    }

    @Test func usesMedia2OnTheCamerasHostWhenMedia1HasNone() async {
        let fake = Fake(.media2)
        #expect(await level(fake).set(0))
        #expect(fake.urls.last == "http://192.168.1.64/onvif/media2")
        #expect(fake.bodies.last!.contains("<tr2:SetAudioOutputConfiguration"))
        #expect(!fake.bodies.last!.contains("ForcePersistence"))
    }

    @Test func aCameraWithoutARangeTakes0To100() async {
        let fake = Fake(.noRange)
        #expect(await level(fake).set(0.4))
        #expect(fake.bodies.last!.contains("<tt:OutputLevel>40</tt:OutputLevel>"))
    }

    @Test func noOutputOrARefusalIsNoLevelAndIsNotAskedAgain() async {
        for camera in [Camera.noOutput, .refusesSet] {
            let fake = Fake(camera)
            let speaker = level(fake)
            #expect(await speaker.set(0.5) == false)
            let calls = fake.bodies.count
            #expect(await speaker.set(0.5) == false)
            #expect(fake.bodies.count == calls)
        }
    }

    @Test func aCameraThatDoesNotAnswerIsAskedAgain() async {
        let fake = Fake(.unreachable)
        let speaker = level(fake)
        #expect(await speaker.set(0.5) == false)
        let calls = fake.bodies.count
        #expect(await speaker.set(0.5) == false)
        #expect(fake.bodies.count > calls)
    }
}
