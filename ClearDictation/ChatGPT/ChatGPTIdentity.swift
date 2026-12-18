import Foundation
import Security

/// Validate the signed identity before associating a registration with this installation.
enum ChatGPTIdentity {
    struct KeySet: Decodable {
        let keys: [Key]
        struct Key: Decodable {
            let kid, kty, n, e: String
            let alg, use: String?
        }
    }
    static let invalid = ChatGPTSignInError("Couldn’t verify the identity returned by OpenAI.")

    struct Identity {
        let subject: String
        let email: String?
    }

    static func verify(_ jwt: String, keys: KeySet, clientID: String, nonce: String) throws -> Identity {
        let parts = jwt.components(separatedBy: ".")
        guard parts.count == 3,
              let header = try JSONSerialization.jsonObject(with: decode(parts[0])) as? [String: Any],
              header["alg"] as? String == "RS256", let kid = header["kid"] as? String,
              let key = keys.keys.first(where: {
                  $0.kid == kid && $0.kty == "RSA" && ($0.alg ?? "RS256") == "RS256" && ($0.use ?? "sig") == "sig"
              }) else { throw invalid }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        let modulus = try decode(key.n)
        guard modulus.count >= 256 else { throw invalid }
        let der = try element(0x30, integer(modulus) + integer(decode(key.e)))
        guard let publicKey = SecKeyCreateWithData(der as CFData, attributes, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                  Data("\(parts[0]).\(parts[1])".utf8) as CFData, try decode(parts[2]) as CFData, nil),
              let claims = try JSONSerialization.jsonObject(with: decode(parts[1])) as? [String: Any],
              claims["iss"] as? String == "https://auth.openai.com",
              claims["nonce"] as? String == nonce,
              let expiry = claims["exp"] as? Double, expiry > Date().timeIntervalSince1970,
              let subject = claims["sub"] as? String, !subject.isEmpty else { throw invalid }
        let audience = claims["aud"] as? [String] ?? [claims["aud"] as? String ?? ""]
        guard audience.contains(clientID),
              audience.count == 1 && claims["azp"] == nil || claims["azp"] as? String == clientID else { throw invalid }
        return Identity(subject: subject, email: claims["email"] as? String)
    }

    private static func decode(_ value: String) throws -> Data {
        let base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4)),
              !bytes.isEmpty else { throw invalid }
        return bytes
    }

    // SecKey accepts a PKCS#1 sequence of two positive DER integers.
    private static func integer(_ bytes: Data) throws -> Data {
        try element(0x02, bytes[0] >= 128 ? Data([0]) + bytes : bytes)
    }

    private static func element(_ tag: UInt8, _ bytes: Data) throws -> Data {
        let n = bytes.count
        guard n <= 65535 else { throw invalid }
        let length: [UInt8] = n < 128 ? [UInt8(n)] :
            n < 256 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 255)]
        return Data([tag] + length) + bytes
    }
}
