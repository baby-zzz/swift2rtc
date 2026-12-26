import CommonCrypto
import CryptoKit
import Foundation
import Swift2RTCCore

// The login of TP-Link Tapo's own two-way audio ("Streamd" on port 8800). The protocol follows go2rtc's pkg/tapo
// (https://github.com/AlexxIT/go2rtc, MIT License, Copyright (c) 2022 Alexey Khit) and pytapo's media session
// (https://github.com/JurajNyiri/pytapo, MIT License, Copyright (c) 2021 Juraj Nyíri).

/// Which hash of the TP-Link password stands in for the Digest password
public enum TapoHash: Sendable, Equatable {
    /// `encrypt_type="3"` in the challenge
    case sha256
    /// Older firmware, and the one retry of firmware that advertises 3 but wants MD5
    case md5
}

/// The TP-Link account password as Streamd's login wants it: its SHA-256 and MD5, upper-case hex. Keep these (as secretly
/// as the password itself), not the password. `md5Preferred`: this camera accepted MD5 after refusing SHA-256, so MD5 goes
/// first from then on.
public struct TapoKey: Sendable, Equatable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public var sha256: String
    public var md5: String
    public var md5Preferred: Bool

    public init(sha256: String, md5: String, md5Preferred: Bool = false) {
        self.sha256 = sha256
        self.md5 = md5
        self.md5Preferred = md5Preferred
    }

    public init(password: String) {
        let bytes = Data(password.utf8)
        self.init(sha256: TapoDigest.hex(SHA256.hash(data: bytes)).uppercased(), md5: HTTPDigest.md5(password).uppercased())
    }

    func hashed(_ hash: TapoHash) -> String { hash == .sha256 ? sha256 : md5 }

    /// Never in logs
    public var description: String { "TapoKey(md5Preferred: \(md5Preferred))" }
    public var debugDescription: String { description }
}

/// Streamd's Digest login (RFC 7616 with MD5 and qop `auth`, the user is always `admin`)
enum TapoDigest {
    static let username = "admin"
    static let uri = "/stream"
    static let nonceCount = "00000001"

    struct Challenge: Equatable {
        var realm: String
        var nonce: String
        var qop: String
        var opaque: String?
        var encryptType: String?
    }

    static func challenge(_ header: String?) -> Challenge? {
        guard let trimmed = header?.trimmingCharacters(in: .whitespaces), trimmed.lowercased().hasPrefix("digest") else { return nil }
        let parameters = HTTPDigest.parameters(String(trimmed.dropFirst("Digest".count)))
        guard let realm = parameters["realm"], let nonce = parameters["nonce"] else { return nil }
        return Challenge(realm: realm, nonce: nonce, qop: parameters["qop"] ?? "auth", opaque: parameters["opaque"], encryptType: parameters["encrypt_type"])
    }

    static func firstHash(_ challenge: Challenge, _ key: TapoKey) -> TapoHash {
        challenge.encryptType == "3" && !key.md5Preferred ? .sha256 : .md5
    }

    /// HA1 = MD5(admin:realm:hash), HA2 = MD5(POST:/stream), response = MD5(HA1:nonce:nc:cnonce:qop:HA2)
    static func response(_ challenge: Challenge, hashed: String, cnonce: String) -> String {
        let ha1 = HTTPDigest.md5("\(username):\(challenge.realm):\(hashed)")
        let ha2 = HTTPDigest.md5("POST:\(uri)")
        return HTTPDigest.md5("\(ha1):\(challenge.nonce):\(nonceCount):\(cnonce):\(challenge.qop):\(ha2)")
    }

    /// The `Authorization` value, as go2rtc writes it
    static func authorization(_ challenge: Challenge, hashed: String, cnonce: String) -> String {
        var value = "Digest username=\"\(username)\", realm=\"\(challenge.realm)\", nonce=\"\(challenge.nonce)\", uri=\"\(uri)\", qop=\(challenge.qop)"
        value += ", nc=\(nonceCount), cnonce=\"\(cnonce)\", response=\"\(response(challenge, hashed: hashed, cnonce: cnonce))\""
        if let opaque = challenge.opaque { value += ", opaque=\"\(opaque)\", algorithm=MD5" }
        return value
    }

    static func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
}

/// Decrypts the camera's parts marked `X-If-Encrypt: 1`: AES-128-CBC, PKCS#7, key MD5(nonce:hash), IV MD5(user:nonce), the
/// IV reset for every part. From the login answer's `Key-Exchange` header. The camera dictates the mode.
struct TapoCipher {
    private let key: [UInt8]
    private let iv: [UInt8]

    init(nonce: String, hashed: String, username: String) {
        key = Array(Insecure.MD5.hash(data: Data("\(nonce):\(hashed)".utf8)))
        iv = Array(Insecure.MD5.hash(data: Data("\(username):\(nonce)".utf8)))
    }

    /// nil without a usable header; go2rtc: a `username="none"` exchange uses the firmware's fixed key (CVE-2022-37255)
    init?(keyExchange: String?, hashed: String) {
        guard let keyExchange else { return nil }
        let parameters = HTTPDigest.parameters(keyExchange)
        guard let nonce = parameters["nonce"] else { return nil }
        if parameters["username"] == "none" {
            self.init(nonce: nonce, hashed: "TPL075526460603", username: "none")
        } else {
            self.init(nonce: nonce, hashed: hashed, username: TapoDigest.username)
        }
    }

    /// nil when the bytes do not decrypt
    func decrypt(_ data: Data) -> Data? {
        if data.isEmpty { return data }
        var out = [UInt8](repeating: 0, count: data.count + kCCBlockSizeAES128)
        var written = 0
        let status = data.withUnsafeBytes { input in
            CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), key, key.count, iv,
                    input.baseAddress, input.count, &out, out.count, &written)
        }
        return status == kCCSuccess ? Data(out.prefix(written)) : nil
    }
}
