import Foundation

/// A camera speaker's level through ONVIF: its first AudioOutputConfiguration (Media1 on the media service, else Media2 on
/// the service GetServices names), scaled over the range GetAudioOutputConfigurationOptions gives (0...100 when it gives
/// none), set with SetAudioOutputConfiguration with every other field kept. Found once; a camera without one, or that
/// refuses the change, stays at "no level" (scale the samples sent instead). A camera that does not answer is asked again
/// next time.
///
/// As `OnvifClient`: not thread-safe, use it from one actor.
public final class OnvifSpeakerLevel {
    static let media2Namespace = "http://www.onvif.org/ver20/media/wsdl"
    public static let defaultRange = 0...100

    struct Configuration: Equatable {
        var token: String
        var name: String
        var useCount: Int
        var outputToken: String
        var sendPrimacy: String?
        var outputLevel: Int
    }

    private struct Target {
        var url: String
        var media2: Bool
        var configuration: Configuration
        var range: ClosedRange<Int>
    }

    private let client: OnvifClient
    private let mediaURL: String
    private let logger: any Swift2RTCLogger
    private var target: Target?
    private var unavailable = false

    /// - Parameters:
    ///   - client: the camera's device service and login
    ///   - mediaURL: its Media1 service
    public init(client: OnvifClient, mediaURL: String, logger: any Swift2RTCLogger = NoopLogger()) {
        self.client = client
        self.mediaURL = mediaURL
        self.logger = logger
    }

    /// Sets the speaker to `fraction` (0...1) of its range; false when the camera has no level, refused it or did not answer
    public func set(_ fraction: Float) async -> Bool {
        if unavailable { return false }
        do {
            guard let found = try await located() else {
                unavailable = true
                return false
            }
            let span = Float(found.range.upperBound - found.range.lowerBound)
            var configuration = found.configuration
            configuration.outputLevel = found.range.lowerBound + Int((min(max(fraction, 0), 1) * span).rounded())
            _ = try await client.call(found.url, Self.setBody(found.media2, configuration))
            logger.log(.info, "speaker level \(configuration.outputLevel) of \(found.range)")
            return true
        } catch OnvifError.unreachable, OnvifError.notLocal {
            return false
        } catch is CancellationError {
            return false
        } catch {
            logger.log(.info, "speaker level refused")
            unavailable = true
            return false
        }
    }

    private func located() async throws -> Target? {
        if let target { return target }
        if !client.clockSynced { try await client.syncClock() }
        if let found = try await locate(mediaURL, media2: false) {
            target = found
        } else if let url = try await media2URL() {
            target = try await locate(url, media2: true)
        }
        return target
    }

    private func media2URL() async throws -> String? {
        do {
            let xml = try await client.call(client.deviceURL, OnvifSoap.getServices)
            let service = xml.descendant("GetServicesResponse")?.descendants("Service").first { $0.child("Namespace")?.text == Self.media2Namespace }
            guard let address = service?.child("XAddr")?.text, !address.isEmpty else { return nil }
            return OnvifURLs.onHost(address, reference: client.deviceURL)
        } catch OnvifError.fault, OnvifError.invalidResponse {
            return nil
        }
    }

    /// The configuration and range at `url`; nil when that service has none or does not know the call
    private func locate(_ url: String, media2: Bool) async throws -> Target? {
        let first: Configuration
        do {
            guard let found = try Self.configurations(await client.call(url, Self.getBody(media2))).first else { return nil }
            first = found
        } catch OnvifError.fault, OnvifError.http, OnvifError.invalidResponse {
            return nil
        }
        var range: ClosedRange<Int>?
        do {
            range = Self.levelRange(try await client.call(url, Self.optionsBody(media2, token: first.token)))
        } catch OnvifError.fault, OnvifError.invalidResponse {
            range = nil
        }
        return Target(url: url, media2: media2, configuration: first, range: range ?? Self.defaultRange)
    }

    // MARK: Bodies and answers (Media1 `trt` and Media2 `tr2` share the `tt` type)

    private static func prefix(_ media2: Bool) -> String { media2 ? "tr2" : "trt" }
    private static func declaration(_ media2: Bool) -> String { media2 ? " xmlns:tr2=\"\(media2Namespace)\"" : "" }

    static func getBody(_ media2: Bool) -> String { "<\(prefix(media2)):GetAudioOutputConfigurations\(declaration(media2)) />" }

    static func optionsBody(_ media2: Bool, token: String) -> String {
        let p = prefix(media2)
        return "<\(p):GetAudioOutputConfigurationOptions\(declaration(media2))><\(p):ConfigurationToken>\(SoapXML.escape(token))</\(p):ConfigurationToken>"
            + "</\(p):GetAudioOutputConfigurationOptions>"
    }

    /// Every field of `configuration` (Media1 also asks whether to persist it: yes)
    static func setBody(_ media2: Bool, _ configuration: Configuration) -> String {
        let p = prefix(media2)
        let primacy = configuration.sendPrimacy.map { "<tt:SendPrimacy>\(SoapXML.escape($0))</tt:SendPrimacy>" } ?? ""
        return "<\(p):SetAudioOutputConfiguration\(declaration(media2))><\(p):Configuration token=\"\(SoapXML.escape(configuration.token))\">"
            + "<tt:Name>\(SoapXML.escape(configuration.name))</tt:Name><tt:UseCount>\(configuration.useCount)</tt:UseCount>"
            + "<tt:OutputToken>\(SoapXML.escape(configuration.outputToken))</tt:OutputToken>\(primacy)"
            + "<tt:OutputLevel>\(configuration.outputLevel)</tt:OutputLevel></\(p):Configuration>"
            + (media2 ? "" : "<trt:ForcePersistence>true</trt:ForcePersistence>")
            + "</\(p):SetAudioOutputConfiguration>"
    }

    static func configurations(_ xml: SoapElement) throws -> [Configuration] {
        guard let response = xml.descendant("GetAudioOutputConfigurationsResponse") else {
            throw OnvifError.invalidResponse("GetAudioOutputConfigurationsResponse")
        }
        return response.children("Configurations").compactMap { element in
            guard let token = element.attribute("token"), !token.isEmpty else { return nil }
            let name = element.child("Name")?.text ?? ""
            return Configuration(token: token, name: name.isEmpty ? token : name, useCount: element.child("UseCount").flatMap { Int($0.text) } ?? 1,
                                 outputToken: element.child("OutputToken")?.text ?? "",
                                 sendPrimacy: element.child("SendPrimacy").map(\.text).flatMap { $0.isEmpty ? nil : $0 },
                                 outputLevel: element.child("OutputLevel").flatMap { Int($0.text) } ?? 0)
        }
    }

    static func levelRange(_ xml: SoapElement) -> ClosedRange<Int>? {
        guard let range = xml.descendant("OutputLevelRange"), let min = range.child("Min").flatMap({ Int($0.text) }),
              let max = range.child("Max").flatMap({ Int($0.text) }), max > min else { return nil }
        return min...max
    }
}
