import Foundation
import CommonCrypto
import Security

/// Sealed video clips, the same format the Android app uses:
/// "MNOTXT1 " + base64(iv) + newline + base64(AES-CTR ciphertext with a key kept on this phone).
/// A sealed attachment stays in the app's private folder and is decrypted on the fly when the
/// page previews, restores or exports it.
enum MightySeal {
    static let magic = "MNOTXT1 "
    private static let magicData = Data(magic.utf8)
    private static let defaultsKey = "mn.seal.key"

    static func key() -> Data {
        if let stored = UserDefaults.standard.string(forKey: defaultsKey),
           let data = Data(base64Encoded: stored), data.count == 32 {
            return data
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, 32, &bytes)
        let data = Data(bytes)
        UserDefaults.standard.set(data.base64EncodedString(), forKey: defaultsKey)
        return data
    }

    static func randomIV() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &bytes)
        return Data(bytes)
    }

    static func isSealed(data: Data) -> Bool {
        return data.count >= magicData.count && data.prefix(magicData.count) == magicData
    }

    static func isSealedFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: magicData.count) else { return false }
        return head == magicData
    }

    private static func ctr(_ data: Data, key: Data, iv: Data, encrypt: Bool) -> Data? {
        var cryptor: CCCryptorRef?
        let created: CCCryptorStatus = key.withUnsafeBytes { keyPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(
                    CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard created == kCCSuccess, let ref = cryptor else { return nil }
        defer { CCCryptorRelease(ref) }
        if data.isEmpty { return Data() }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let outLen = out.count
        let updated: CCCryptorStatus = data.withUnsafeBytes { dataPtr in
            out.withUnsafeMutableBytes { outPtr in
                CCCryptorUpdate(ref, dataPtr.baseAddress, data.count, outPtr.baseAddress, outLen, &moved)
            }
        }
        guard updated == kCCSuccess else { return nil }
        var finalMoved = 0
        let finalized: CCCryptorStatus = out.withUnsafeMutableBytes { outPtr in
            CCCryptorFinal(ref, outPtr.baseAddress?.advanced(by: moved), outLen - moved, &finalMoved)
        }
        guard finalized == kCCSuccess else { return nil }
        let total = moved + finalMoved
        if total < out.count {
            out.removeSubrange(total..<out.count)
        }
        return out
    }

    static func seal(_ plain: Data) -> Data? {
        let iv = randomIV()
        guard let cipher = ctr(plain, key: key(), iv: iv, encrypt: true) else { return nil }
        var out = Data(magic.utf8)
        out.append(Data(iv.base64EncodedString().utf8))
        out.append(0x0A)
        out.append(Data(cipher.base64EncodedString().utf8))
        return out
    }

    static func unseal(_ raw: Data) -> Data? {
        guard isSealed(data: raw), let newline = raw.firstIndex(of: 0x0A) else { return nil }
        let header = String(decoding: raw[raw.startIndex..<newline], as: UTF8.self)
        let ivB64 = header.dropFirst(magic.count).trimmingCharacters(in: .whitespaces)
        guard let iv = Data(base64Encoded: ivB64), iv.count == 16 else { return nil }
        let body = raw[(newline + 1)...]
        guard let cipher = Data(base64Encoded: body, options: .ignoreUnknownCharacters) else { return nil }
        return ctr(cipher, key: key(), iv: iv, encrypt: false)
    }

    /// Playable bytes for a stored attachment: decrypted when the file is sealed.
    static func plainData(at url: URL) -> Data? {
        guard let raw = try? Data(contentsOf: url) else { return nil }
        if isSealed(data: raw) {
            return unseal(raw)
        }
        return raw
    }

    static func plainSize(at url: URL) -> Int64? {
        if isSealedFile(url) {
            guard let plain = plainData(at: url) else { return nil }
            return Int64(plain.count)
        }
        return ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
    }
}
