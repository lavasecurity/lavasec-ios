import XCTest
import LavaSecAppServices
import LavaSecKit

final class PortableBackupFileTests: XCTestCase {
    private let payload = BackupConfigurationPayload(configuration: AppConfiguration(allowedDomains: ["school.example"]))
    private let output = Data(repeating: 7, count: 32)
    private let credential = PortableBackupFile.Passkey(credentialID: "dGVzdA", salt: Data(repeating: 3, count: 32))

    func testTwoIndependentUnlockMethodsAndFreshExports() throws {
        let phrase = try BackupRecoveryPhrase.generate()
        let bytes = try PortableBackupFile.seal(payload, phrase: phrase, passkey: (credential, output))
        let file = try PortableBackupFile(data: bytes)
        XCTAssertEqual(file.passkey?.salt, credential.salt)
        XCTAssertEqual(try file.unlock(prfOutput: output), payload)
        XCTAssertEqual(try file.unlock(phrase: phrase.uppercased().replacingOccurrences(of: " ", with: "-")), payload)
        XCTAssertThrowsError(try file.unlock(prfOutput: Data(repeating: 4, count: 32)))
        XCTAssertThrowsError(try file.unlock(phrase: BackupRecoveryPhrase.generate()))
        let text = String(decoding: bytes, as: UTF8.self)
        for secret in [phrase, "school.example", "keychain", "serverRecoveryShare", output.base64EncodedString()] {
            XCTAssertFalse(text.contains(secret))
        }
        let second = try PortableBackupFile.seal(payload, phrase: phrase)
        XCTAssertNotEqual(second, try PortableBackupFile.seal(payload, phrase: phrase))
        let offline = try PortableBackupFile(data: second)
        XCTAssertNil(offline.passkey)
        XCTAssertThrowsError(try offline.unlock(prfOutput: output))
        XCTAssertEqual(try offline.unlock(phrase: phrase), payload)
    }

    func testCorruptionAndBounds() throws {
        let phrase = try BackupRecoveryPhrase.generate()
        let bytes = try PortableBackupFile.seal(payload, phrase: phrase, passkey: (credential, output))
        let text = String(decoding: bytes, as: UTF8.self)
        func changed(_ a: String, _ b: String) throws -> PortableBackupFile {
            try PortableBackupFile(data: Data(text.replacingOccurrences(of: a, with: b).utf8))
        }
        XCTAssertThrowsError(try changed("210000", "999999999"))
        XCTAssertThrowsError(try changed("recoveryPhrase", "keychain"))
        XCTAssertThrowsError(try changed("\"version\":2", "\"version\":3"))
        XCTAssertThrowsError(try changed("\"version\":2", "\"version\":2,\"version\":2"))
        XCTAssertThrowsError(try PortableBackupFile(data: bytes.dropLast()))
        XCTAssertThrowsError(try PortableBackupFile(data: Data(count: PortableBackupFile.maximumBytes + 1)))
        let tampered = try changed(credential.credentialID, "eGVzdA")
        XCTAssertThrowsError(try tampered.unlock(phrase: phrase))
        XCTAssertThrowsError(try tampered.unlock(prfOutput: output))
        XCTAssertThrowsError(try PortableBackupFile.seal(payload, phrase: ""))
    }

    func testPasskeyHandleMustBeCanonicalBeforeRequestingCredentials() throws {
        let phrase = try BackupRecoveryPhrase.generate()
        for id in ["a", "dGVzdB", "dGVzdA=="] {
            let invalid = PortableBackupFile.Passkey(credentialID: id, salt: credential.salt)
            XCTAssertThrowsError(try PortableBackupFile.seal(payload, phrase: phrase, passkey: (invalid, output)))
        }
    }

    func testBoundsApplyToEncodedDocumentAndStream() throws {
        let phrase = try BackupRecoveryPhrase.generate()
        let large = BackupConfigurationPayload(configuration: AppConfiguration(),
            catalogVersionHint: String(repeating: "a", count: PortableBackupFile.maximumBytes * 3 / 4))
        XCTAssertThrowsError(try PortableBackupFile.seal(large, phrase: phrase)) { error in
            guard case PortableBackupFile.Failure.tooLarge = error else { return XCTFail("Wrong size error") }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(count: PortableBackupFile.maximumBytes + 1).write(to: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        XCTAssertThrowsError(try PortableBackupFile.read(from: handle)) { error in
            guard case PortableBackupFile.Failure.tooLarge = error else { return XCTFail("Wrong stream error") }
        }
    }
}
