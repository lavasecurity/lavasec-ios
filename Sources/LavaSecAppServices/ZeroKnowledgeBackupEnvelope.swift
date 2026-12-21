import CommonCrypto
import LavaSecKit
import CryptoKit
import Foundation
import Security

package enum ZeroKnowledgeBackupEnvelopeError: Error, Equatable, Sendable {
    case invalidBase64
    case invalidCiphertext
    case keyDerivationFailed(Int32)
    case missingKeySlot
    case missingServerRecoveryShare
    case randomBytesFailed(Int32)
    case unsupportedKeyDerivationFunction(String)
    case unsupportedEnvelopeVersion(Int)
}

/// Persisted discriminator for a secret that can unwrap the envelope's payload key.
public enum ZeroKnowledgeBackupKeySlotKind: String, Codable, Equatable, Sendable {
    /// Slot derived from a recovery phrase combined with a server-held share.
    case assistedRecovery
    /// Slot derived from the user's backup password.
    case password
    /// Legacy slot derived directly from a recovery phrase.
    case recoveryPhrase
    /// Slot derived from a device-local keychain secret.
    case keychain
    /// Slot derived from passkey secret material or an authenticator PRF output.
    case passkey
}

/// Derives the versioned secret used by assisted-recovery key slots.
public enum BackupAssistedRecoverySecret {
    /// Generates a new URL-safe random server share.
    public static func makeServerShare() throws -> String {
        try BackupDeviceSecret.generate()
    }

    /// Normalizes the phrase and hashes it with the server share into URL-safe key material.
    public static func combinedSecret(recoveryPhrase: String, serverRecoveryShare: String) -> String {
        let normalizedPhrase = BackupRecoveryPhrase.phrase(
            from: BackupRecoveryPhrase.words(from: recoveryPhrase)
        )
        let material = "LavaSec assisted recovery v1\u{0}\(serverRecoveryShare)\u{0}\(normalizedPhrase)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return Data(digest)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Serialized metadata and ciphertext for one payload-key unlock path.
public struct ZeroKnowledgeBackupKeySlot: Codable, Equatable, Sendable {
    /// Unlock-path discriminator persisted with the slot.
    public let kind: ZeroKnowledgeBackupKeySlotKind
    /// Key-derivation identifier persisted with the slot.
    public let kdf: String
    /// Base64-encoded salt or PRF input used by the slot.
    public let salt: String
    /// PBKDF iteration count; PRF-produced slots store zero.
    public let iterations: Int
    /// Base64-encoded AES-GCM box containing the wrapped payload key.
    public let wrappedKey: String
    /// Passkey credential identifier associated with the slot, when present.
    public let credentialID: String?

    /// Stores the supplied serialized slot fields without validating their coherence.
    public init(
        kind: ZeroKnowledgeBackupKeySlotKind,
        kdf: String,
        salt: String,
        iterations: Int,
        wrappedKey: String,
        credentialID: String? = nil
    ) {
        self.kind = kind
        self.kdf = kdf
        self.salt = salt
        self.iterations = iterations
        self.wrappedKey = wrappedKey
        self.credentialID = credentialID
    }
}

/// Serialized encrypted backup payload and the independent key slots that can unlock it.
public struct ZeroKnowledgeBackupEnvelope: Codable, Equatable, Sendable {
    /// Schema version emitted by current envelope factories.
    public static let currentSchemaVersion = 1
    /// Cryptographic envelope version accepted and emitted by current operations.
    public static let currentEnvelopeVersion = 1
    /// PBKDF2 iteration count used by production factories unless a caller overrides it.
    public static let defaultPasswordIterations = 210_000
    /// Maximum accepted PBKDF2 iterations per slot, including legacy slots.
    public static let maximumPasswordIterations = 1_000_000
    package static let testingPasswordIterations = 8
    private static let supportedKeyDerivationFunction = "PBKDF2-HMAC-SHA256"
    private static let prfKeyDerivationFunction = "HKDF-SHA256"
    private static let prfHKDFInfo = Data("LavaSec passkey backup PRF v1".utf8)

    /// Persisted payload-schema version; direct initialization preserves the supplied value.
    public let schemaVersion: Int
    /// Persisted cryptographic envelope version; direct initialization preserves the supplied value.
    public let envelopeVersion: Int
    /// Persisted cipher identifier; current factories emit `AES-256-GCM`.
    public let cipher: String
    /// Base64-encoded AES-GCM box containing the configuration payload.
    public let payloadCiphertext: String
    /// Serialized unlock paths for the shared payload key.
    public let keySlots: [ZeroKnowledgeBackupKeySlot]
    /// Server-held assisted-recovery share, when that recovery mode is configured.
    public let serverRecoveryShare: String?
    /// Recorded payload-ciphertext byte count.
    public let ciphertextByteSize: Int
    /// Timestamp assigned when the envelope was produced or directly initialized.
    public let createdAt: Date

    /// Stores serialized envelope fields without validating versions, cipher, or key-slot coherence.
    public init(
        schemaVersion: Int = currentSchemaVersion,
        envelopeVersion: Int = currentEnvelopeVersion,
        cipher: String = "AES-256-GCM",
        payloadCiphertext: String,
        keySlots: [ZeroKnowledgeBackupKeySlot],
        serverRecoveryShare: String? = nil,
        ciphertextByteSize: Int,
        createdAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.envelopeVersion = envelopeVersion
        self.cipher = cipher
        self.payloadCiphertext = payloadCiphertext
        self.keySlots = keySlots
        self.serverRecoveryShare = serverRecoveryShare
        self.ciphertextByteSize = ciphertextByteSize
        self.createdAt = createdAt
    }

    /// Estimates encoded storage as payload JSON plus fixed and per-slot overhead.
    public static func estimatedByteSize(
        for payload: BackupConfigurationPayload,
        keySlotCount: Int
    ) throws -> Int {
        let encoder = makeJSONEncoder()
        let payloadSize = try encoder.encode(payload).count
        return payloadSize + 1_024 + max(0, keySlotCount) * 512
    }

    /// Seals a payload with password and recovery-phrase PBKDF2 key slots.
    public static func make(
        payload: BackupConfigurationPayload,
        password: String,
        recoveryPhrase: String,
        passwordIterations: Int = defaultPasswordIterations
    ) throws -> ZeroKnowledgeBackupEnvelope {
        return try make(
            payload: payload,
            password: password,
            recoveryPhrase: recoveryPhrase,
            passwordIterations: passwordIterations,
            createdAt: Date()
        )
    }

    package static func makeForTesting(
        payload: BackupConfigurationPayload,
        password: String,
        recoveryPhrase: String
    ) throws -> ZeroKnowledgeBackupEnvelope {
        return try make(
            payload: payload,
            password: password,
            recoveryPhrase: recoveryPhrase,
            passwordIterations: testingPasswordIterations,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// Seals a payload with device and assisted-recovery slots plus an optional passkey slot.
    public static func makePasswordless(
        payload: BackupConfigurationPayload,
        deviceSecret: String,
        serverRecoveryShare: String? = nil,
        recoveryPhrase: String,
        passkeySecret: String? = nil,
        passkeyCredentialID: String? = nil,
        passwordIterations: Int = defaultPasswordIterations
    ) throws -> ZeroKnowledgeBackupEnvelope {
        let effectiveServerRecoveryShare = try serverRecoveryShare ?? BackupAssistedRecoverySecret.makeServerShare()
        let assistedRecoverySecret = BackupAssistedRecoverySecret.combinedSecret(
            recoveryPhrase: recoveryPhrase,
            serverRecoveryShare: effectiveServerRecoveryShare
        )
        var slotSecrets: [(kind: ZeroKnowledgeBackupKeySlotKind, secret: String, salt: Data?, credentialID: String?)] = [
            (.keychain, deviceSecret, nil, nil)
        ]
        slotSecrets.append((.assistedRecovery, assistedRecoverySecret, nil, nil))
        if let passkeySecret, !passkeySecret.isEmpty {
            slotSecrets.append((.passkey, passkeySecret, nil, passkeyCredentialID))
        }

        return try make(
            payload: payload,
            slotSecrets: slotSecrets,
            passwordIterations: passwordIterations,
            serverRecoveryShare: effectiveServerRecoveryShare,
            createdAt: Date()
        )
    }

    package static func makePasswordlessForTesting(
        payload: BackupConfigurationPayload,
        deviceSecret: String,
        serverRecoveryShare: String? = nil,
        recoveryPhrase: String,
        passkeySecret: String? = nil,
        passkeyCredentialID: String? = nil
    ) throws -> ZeroKnowledgeBackupEnvelope {
        let effectiveServerRecoveryShare = try serverRecoveryShare ?? BackupAssistedRecoverySecret.makeServerShare()
        let assistedRecoverySecret = BackupAssistedRecoverySecret.combinedSecret(
            recoveryPhrase: recoveryPhrase,
            serverRecoveryShare: effectiveServerRecoveryShare
        )
        var slotSecrets: [(kind: ZeroKnowledgeBackupKeySlotKind, secret: String, salt: Data?, credentialID: String?)] = [
            (.keychain, deviceSecret, nil, nil)
        ]
        slotSecrets.append((.assistedRecovery, assistedRecoverySecret, nil, nil))
        if let passkeySecret, !passkeySecret.isEmpty {
            slotSecrets.append((.passkey, passkeySecret, nil, passkeyCredentialID))
        }

        return try make(
            payload: payload,
            slotSecrets: slotSecrets,
            passwordIterations: testingPasswordIterations,
            serverRecoveryShare: effectiveServerRecoveryShare,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// Build a passwordless envelope whose passkey slot is wrapped with an authenticator
    /// **PRF / `hmac-secret`** output (HKDF-derived), not a server-stored secret. The PRF output
    /// never leaves the client, so this passkey slot is genuinely zero-knowledge: no server-held
    /// value unwraps it. The `passkeyPRFSalt` is the non-secret PRF input persisted in the slot so
    /// restore can reproduce the same PRF output.
    public static func makeWithPRF(
        payload: BackupConfigurationPayload,
        deviceSecret: String,
        serverRecoveryShare: String? = nil,
        recoveryPhrase: String,
        passkeyPRFOutput: Data,
        passkeyPRFSalt: Data,
        passkeyCredentialID: String,
        passwordIterations: Int = defaultPasswordIterations,
        createdAt: Date = Date()
    ) throws -> ZeroKnowledgeBackupEnvelope {
        let effectiveServerRecoveryShare = try serverRecoveryShare ?? BackupAssistedRecoverySecret.makeServerShare()
        let assistedRecoverySecret = BackupAssistedRecoverySecret.combinedSecret(
            recoveryPhrase: recoveryPhrase,
            serverRecoveryShare: effectiveServerRecoveryShare
        )

        let payloadData = try makeJSONEncoder().encode(payload)
        let rawPayloadKey = try randomData(byteCount: 32)
        let payloadKey = SymmetricKey(data: rawPayloadKey)
        let sealedPayload = try AES.GCM.seal(payloadData, using: payloadKey)

        guard let payloadCiphertext = sealedPayload.combined else {
            throw ZeroKnowledgeBackupEnvelopeError.invalidCiphertext
        }

        let keySlots = [
            try makeKeySlot(
                kind: .keychain,
                secret: deviceSecret,
                rawPayloadKey: rawPayloadKey,
                iterations: passwordIterations
            ),
            try makeKeySlot(
                kind: .assistedRecovery,
                secret: assistedRecoverySecret,
                rawPayloadKey: rawPayloadKey,
                iterations: passwordIterations
            ),
            try makePRFKeySlot(
                rawPayloadKey: rawPayloadKey,
                prfOutput: passkeyPRFOutput,
                salt: passkeyPRFSalt,
                credentialID: passkeyCredentialID
            )
        ]

        return ZeroKnowledgeBackupEnvelope(
            payloadCiphertext: payloadCiphertext.base64EncodedString(),
            keySlots: keySlots,
            serverRecoveryShare: effectiveServerRecoveryShare,
            ciphertextByteSize: payloadCiphertext.count,
            createdAt: createdAt
        )
    }

    package static func makeWithPRFForTesting(
        payload: BackupConfigurationPayload,
        deviceSecret: String,
        serverRecoveryShare: String? = nil,
        recoveryPhrase: String,
        passkeyPRFOutput: Data,
        passkeyPRFSalt: Data,
        passkeyCredentialID: String
    ) throws -> ZeroKnowledgeBackupEnvelope {
        try makeWithPRF(
            payload: payload,
            deviceSecret: deviceSecret,
            serverRecoveryShare: serverRecoveryShare,
            recoveryPhrase: recoveryPhrase,
            passkeyPRFOutput: passkeyPRFOutput,
            passkeyPRFSalt: passkeyPRFSalt,
            passkeyCredentialID: passkeyCredentialID,
            passwordIterations: testingPasswordIterations,
            createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    /// Unwraps the password slot and decrypts the configuration payload.
    public func decryptWithPassword(_ password: String) throws -> BackupConfigurationPayload {
        try decrypt(using: password, slotKind: .password)
    }

    /// Unwraps the device-keychain slot and decrypts the configuration payload.
    public func decryptWithKeychainSecret(_ secret: String) throws -> BackupConfigurationPayload {
        try decrypt(using: secret, slotKind: .keychain)
    }

    /// Unwraps a legacy direct recovery-phrase slot and decrypts the configuration payload.
    public func decryptWithRecoveryPhrase(_ phrase: String) throws -> BackupConfigurationPayload {
        try decrypt(using: phrase, slotKind: .recoveryPhrase)
    }

    /// Combines the phrase with the stored server share to decrypt through assisted recovery.
    public func decryptWithAssistedRecoveryPhrase(_ phrase: String) throws -> BackupConfigurationPayload {
        guard let serverRecoveryShare, !serverRecoveryShare.isEmpty else {
            throw ZeroKnowledgeBackupEnvelopeError.missingServerRecoveryShare
        }

        let assistedRecoverySecret = BackupAssistedRecoverySecret.combinedSecret(
            recoveryPhrase: phrase,
            serverRecoveryShare: serverRecoveryShare
        )
        return try decrypt(using: assistedRecoverySecret, slotKind: .assistedRecovery)
    }

    /// Unwraps a PBKDF2 passkey-secret slot and decrypts the configuration payload.
    public func decryptWithPasskeySecret(_ secret: String) throws -> BackupConfigurationPayload {
        try decrypt(using: secret, slotKind: .passkey)
    }

    /// Decrypt the PRF-derived passkey slot using the authenticator's PRF output. The slot's stored
    /// salt is the PRF input; the caller obtains `prfOutput` from a passkey assertion with that
    /// salt. No server-held value participates.
    public func decryptWithPasskeyPRFOutput(_ prfOutput: Data) throws -> BackupConfigurationPayload {
        guard envelopeVersion == Self.currentEnvelopeVersion else {
            throw ZeroKnowledgeBackupEnvelopeError.unsupportedEnvelopeVersion(envelopeVersion)
        }

        guard let slot = keySlots.first(where: { $0.kind == .passkey }) else {
            throw ZeroKnowledgeBackupEnvelopeError.missingKeySlot
        }

        guard slot.kdf == Self.prfKeyDerivationFunction else {
            throw ZeroKnowledgeBackupEnvelopeError.unsupportedKeyDerivationFunction(slot.kdf)
        }

        let salt = try decodeBase64(slot.salt)
        let wrappedPayloadKey = try decodeBase64(slot.wrappedKey)
        let wrappingKey = Self.derivePRFKey(prfOutput: prfOutput, salt: salt)
        let wrappedKeyBox = try AES.GCM.SealedBox(combined: wrappedPayloadKey)
        let rawPayloadKey = try AES.GCM.open(wrappedKeyBox, using: wrappingKey)
        let payloadKey = SymmetricKey(data: rawPayloadKey)
        let payloadCiphertextData = try decodeBase64(payloadCiphertext)
        let payloadBox = try AES.GCM.SealedBox(combined: payloadCiphertextData)
        let payloadData = try AES.GCM.open(payloadBox, using: payloadKey)

        return try Self.makeJSONDecoder().decode(BackupConfigurationPayload.self, from: payloadData)
    }

    private static func make(
        payload: BackupConfigurationPayload,
        password: String,
        recoveryPhrase: String,
        passwordIterations: Int,
        createdAt: Date
    ) throws -> ZeroKnowledgeBackupEnvelope {
        try make(
            payload: payload,
            slotSecrets: [
                (.password, password, nil, nil),
                (.recoveryPhrase, recoveryPhrase, nil, nil)
            ],
            passwordIterations: passwordIterations,
            serverRecoveryShare: nil,
            createdAt: createdAt
        )
    }

    private static func make(
        payload: BackupConfigurationPayload,
        slotSecrets: [(kind: ZeroKnowledgeBackupKeySlotKind, secret: String, salt: Data?, credentialID: String?)],
        passwordIterations: Int,
        serverRecoveryShare: String?,
        createdAt: Date
    ) throws -> ZeroKnowledgeBackupEnvelope {
        let payloadData = try makeJSONEncoder().encode(payload)
        let rawPayloadKey = try randomData(byteCount: 32)
        let payloadKey = SymmetricKey(data: rawPayloadKey)
        let sealedPayload = try AES.GCM.seal(payloadData, using: payloadKey)

        guard let payloadCiphertext = sealedPayload.combined else {
            throw ZeroKnowledgeBackupEnvelopeError.invalidCiphertext
        }

        let keySlots = try slotSecrets.map { slot in
            try makeKeySlot(
                kind: slot.kind,
                secret: slot.secret,
                rawPayloadKey: rawPayloadKey,
                salt: slot.salt,
                credentialID: slot.credentialID,
                iterations: passwordIterations
            )
        }

        return ZeroKnowledgeBackupEnvelope(
            payloadCiphertext: payloadCiphertext.base64EncodedString(),
            keySlots: keySlots,
            serverRecoveryShare: serverRecoveryShare,
            ciphertextByteSize: payloadCiphertext.count,
            createdAt: createdAt
        )
    }

    private static func makeKeySlot(
        kind: ZeroKnowledgeBackupKeySlotKind,
        secret: String,
        rawPayloadKey: Data,
        salt providedSalt: Data? = nil,
        credentialID: String? = nil,
        iterations: Int
    ) throws -> ZeroKnowledgeBackupKeySlot {
        let salt = try providedSalt ?? randomData(byteCount: 16)
        let wrappingKey = try deriveKey(secret: secret, salt: salt, iterations: iterations)
        let sealedKey = try AES.GCM.seal(rawPayloadKey, using: wrappingKey)

        guard let wrappedKey = sealedKey.combined else {
            throw ZeroKnowledgeBackupEnvelopeError.invalidCiphertext
        }

        return ZeroKnowledgeBackupKeySlot(
            kind: kind,
            kdf: supportedKeyDerivationFunction,
            salt: salt.base64EncodedString(),
            iterations: iterations,
            wrappedKey: wrappedKey.base64EncodedString(),
            credentialID: credentialID
        )
    }

    private static func makePRFKeySlot(
        rawPayloadKey: Data,
        prfOutput: Data,
        salt: Data,
        credentialID: String
    ) throws -> ZeroKnowledgeBackupKeySlot {
        let wrappingKey = derivePRFKey(prfOutput: prfOutput, salt: salt)
        let sealedKey = try AES.GCM.seal(rawPayloadKey, using: wrappingKey)

        guard let wrappedKey = sealedKey.combined else {
            throw ZeroKnowledgeBackupEnvelopeError.invalidCiphertext
        }

        return ZeroKnowledgeBackupKeySlot(
            kind: .passkey,
            kdf: prfKeyDerivationFunction,
            salt: salt.base64EncodedString(),
            iterations: 0,
            wrappedKey: wrappedKey.base64EncodedString(),
            credentialID: credentialID
        )
    }

    private static func derivePRFKey(prfOutput: Data, salt: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: prfOutput),
            salt: salt,
            info: prfHKDFInfo,
            outputByteCount: 32
        )
    }

    private func decrypt(
        using secret: String,
        slotKind: ZeroKnowledgeBackupKeySlotKind
    ) throws -> BackupConfigurationPayload {
        let payloadKey = SymmetricKey(data: try recoverRawPayloadKey(secret: secret, slotKind: slotKind))
        let payloadCiphertextData = try decodeBase64(payloadCiphertext)
        let payloadBox = try AES.GCM.SealedBox(combined: payloadCiphertextData)
        let payloadData = try AES.GCM.open(payloadBox, using: payloadKey)

        return try Self.makeJSONDecoder().decode(BackupConfigurationPayload.self, from: payloadData)
    }

    /// Recover the shared raw payload key by unwrapping it with the given slot's secret.
    private func recoverRawPayloadKey(
        secret: String,
        slotKind: ZeroKnowledgeBackupKeySlotKind
    ) throws -> Data {
        guard envelopeVersion == Self.currentEnvelopeVersion else {
            throw ZeroKnowledgeBackupEnvelopeError.unsupportedEnvelopeVersion(envelopeVersion)
        }

        guard let slot = keySlots.first(where: { $0.kind == slotKind }) else {
            throw ZeroKnowledgeBackupEnvelopeError.missingKeySlot
        }

        guard slot.kdf == Self.supportedKeyDerivationFunction else {
            throw ZeroKnowledgeBackupEnvelopeError.unsupportedKeyDerivationFunction(slot.kdf)
        }

        let salt = try decodeBase64(slot.salt)
        let wrappedPayloadKey = try decodeBase64(slot.wrappedKey)
        let wrappingKey = try Self.deriveKey(
            secret: secret,
            salt: salt,
            iterations: slot.iterations
        )
        let wrappedKeyBox = try AES.GCM.SealedBox(combined: wrappedPayloadKey)
        return try AES.GCM.open(wrappedKeyBox, using: wrappingKey)
    }

    /// Re-encrypt the envelope's payload with an updated `BackupConfigurationPayload`,
    /// keeping every existing key slot intact. The shared payload key is recovered from the
    /// device-secret (`.keychain`) slot — the only secret available without user
    /// interaction — and the new payload is re-sealed under it. Because the key slots are
    /// unchanged, every existing unlock path (recovery phrase, passkey, assisted recovery)
    /// still works. This lets a backup reflect post-turn-on config/library changes without a
    /// full re-enrollment (the envelope is otherwise only built at turn-on/restore).
    public func resealingPayload(
        _ newPayload: BackupConfigurationPayload,
        deviceSecret: String
    ) throws -> ZeroKnowledgeBackupEnvelope {
        let rawPayloadKey = try recoverRawPayloadKey(secret: deviceSecret, slotKind: .keychain)
        let payloadKey = SymmetricKey(data: rawPayloadKey)
        let payloadData = try Self.makeJSONEncoder().encode(newPayload)
        let sealedPayload = try AES.GCM.seal(payloadData, using: payloadKey)

        guard let payloadCiphertext = sealedPayload.combined else {
            throw ZeroKnowledgeBackupEnvelopeError.invalidCiphertext
        }

        return ZeroKnowledgeBackupEnvelope(
            schemaVersion: schemaVersion,
            envelopeVersion: envelopeVersion,
            cipher: cipher,
            payloadCiphertext: payloadCiphertext.base64EncodedString(),
            keySlots: keySlots,
            serverRecoveryShare: serverRecoveryShare,
            ciphertextByteSize: payloadCiphertext.count,
            createdAt: createdAt
        )
    }

    /// Replace the device-secret (`.keychain`) slot with one wrapped under a NEW device
    /// secret, recovering the shared payload key via the assisted-recovery phrase. Used on a
    /// recovery-phrase restore to a NEW device (which has no pre-existing device secret) so
    /// the restoring device can later re-seal updates with its own device secret. The payload
    /// and every other key slot are unchanged, so all unlock paths keep working.
    public func rekeyingDeviceSlot(
        newDeviceSecret: String,
        unlockingAssistedRecoveryPhrase phrase: String
    ) throws -> ZeroKnowledgeBackupEnvelope {
        guard let serverRecoveryShare, !serverRecoveryShare.isEmpty else {
            throw ZeroKnowledgeBackupEnvelopeError.missingServerRecoveryShare
        }
        let assistedRecoverySecret = BackupAssistedRecoverySecret.combinedSecret(
            recoveryPhrase: phrase,
            serverRecoveryShare: serverRecoveryShare
        )
        let rawPayloadKey = try recoverRawPayloadKey(secret: assistedRecoverySecret, slotKind: .assistedRecovery)
        return try rekeyedDeviceSlot(rawPayloadKey: rawPayloadKey, newDeviceSecret: newDeviceSecret)
    }

    /// Re-key the device slot via a password-style `.recoveryPhrase` slot (older envelopes).
    public func rekeyingDeviceSlot(
        newDeviceSecret: String,
        unlockingRecoveryPhrase phrase: String
    ) throws -> ZeroKnowledgeBackupEnvelope {
        let rawPayloadKey = try recoverRawPayloadKey(secret: phrase, slotKind: .recoveryPhrase)
        return try rekeyedDeviceSlot(rawPayloadKey: rawPayloadKey, newDeviceSecret: newDeviceSecret)
    }

    /// Re-key the device slot via the passkey PRF output (passkey restore to a new device).
    public func rekeyingDeviceSlot(
        newDeviceSecret: String,
        unlockingPasskeyPRFOutput prfOutput: Data
    ) throws -> ZeroKnowledgeBackupEnvelope {
        guard envelopeVersion == Self.currentEnvelopeVersion else {
            throw ZeroKnowledgeBackupEnvelopeError.unsupportedEnvelopeVersion(envelopeVersion)
        }
        guard let slot = keySlots.first(where: { $0.kind == .passkey }) else {
            throw ZeroKnowledgeBackupEnvelopeError.missingKeySlot
        }
        guard slot.kdf == Self.prfKeyDerivationFunction else {
            throw ZeroKnowledgeBackupEnvelopeError.unsupportedKeyDerivationFunction(slot.kdf)
        }
        let salt = try decodeBase64(slot.salt)
        let wrappedPayloadKey = try decodeBase64(slot.wrappedKey)
        let wrappingKey = Self.derivePRFKey(prfOutput: prfOutput, salt: salt)
        let wrappedKeyBox = try AES.GCM.SealedBox(combined: wrappedPayloadKey)
        let rawPayloadKey = try AES.GCM.open(wrappedKeyBox, using: wrappingKey)
        return try rekeyedDeviceSlot(rawPayloadKey: rawPayloadKey, newDeviceSecret: newDeviceSecret)
    }

    private func rekeyedDeviceSlot(
        rawPayloadKey: Data,
        newDeviceSecret: String
    ) throws -> ZeroKnowledgeBackupEnvelope {
        // Preserve the existing keychain slot's iteration count (so testing/production
        // costs are unchanged); fall back to the production default if there's no keychain slot.
        let iterations = keySlots.first(where: { $0.kind == .keychain })?.iterations
            ?? Self.defaultPasswordIterations
        let newKeychainSlot = try Self.makeKeySlot(
            kind: .keychain,
            secret: newDeviceSecret,
            rawPayloadKey: rawPayloadKey,
            iterations: iterations
        )
        var slots = keySlots.filter { $0.kind != .keychain }
        slots.insert(newKeychainSlot, at: 0)
        return ZeroKnowledgeBackupEnvelope(
            schemaVersion: schemaVersion,
            envelopeVersion: envelopeVersion,
            cipher: cipher,
            payloadCiphertext: payloadCiphertext,
            keySlots: slots,
            serverRecoveryShare: serverRecoveryShare,
            ciphertextByteSize: ciphertextByteSize,
            createdAt: createdAt
        )
    }

    private static func deriveKey(secret: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        // Envelope metadata is untrusted. Reject excessive work without clamping the value:
        // changing a valid historical count derives a different key.
        // pinned: ZeroKnowledgeBackupEnvelopeTests.testRejectsExcessiveStoredPBKDFWorkBeforeUnlock
        guard let rounds = UInt32(exactly: iterations), rounds > 0,
              iterations <= maximumPasswordIterations else {
            throw ZeroKnowledgeBackupEnvelopeError.keyDerivationFailed(Int32(kCCParamError))
        }
        let outputByteCount = 32
        var derivedBytes = [UInt8](repeating: 0, count: outputByteCount)
        let passwordData = Data(secret.utf8)

        let status = passwordData.withUnsafeBytes { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                derivedBytes.withUnsafeMutableBufferPointer { derivedBuffer in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        rounds,
                        derivedBuffer.baseAddress,
                        outputByteCount
                    )
                }
            }
        }

        guard status == kCCSuccess else {
            throw ZeroKnowledgeBackupEnvelopeError.keyDerivationFailed(status)
        }

        return SymmetricKey(data: derivedBytes)
    }

    private static func randomData(byteCount: Int) throws -> Data {
        var data = Data(count: byteCount)
        let status = data.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, byteCount, bytes.baseAddress!)
        }

        guard status == errSecSuccess else {
            throw ZeroKnowledgeBackupEnvelopeError.randomBytesFailed(status)
        }

        return data
    }

    private func decodeBase64(_ value: String) throws -> Data {
        guard let data = Data(base64Encoded: value) else {
            throw ZeroKnowledgeBackupEnvelopeError.invalidBase64
        }

        return data
    }

    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeJSONDecoder() -> JSONDecoder {
        JSONDecoder()
    }
}

/// User-selected document. The exact canonical encoding is part of the wire contract.
/// No account identifier, device key or assisted-recovery share belongs in this format.
public struct PortableBackupFile: Sendable {
    /// Hard cap for the picker stream, before decoding or requesting a credential.
    public static let maximumBytes = 8 * 1024 * 1024

    /// Only the public handle and per-export input are needed to request an assertion.
    public struct Passkey: Codable, Sendable {
        /// Base64url credential handle scoped to Lava's relying party.
        public let credentialID: String
        /// Public, independently generated PRF input for this file.
        public let salt: Data
        /// Associates a verified credential with its PRF input.
        public init(credentialID: String, salt: Data) {
            self.credentialID = credentialID
            self.salt = salt
        }
    }

    /// Malformed documents never start a passkey prompt or an expensive derivation.
    public enum Failure: Error { case invalidFile, unsupportedVersion, tooLarge }

    private struct Header: Codable, Sendable {
        let format: String
        let version: Int
        let slots: [ZeroKnowledgeBackupKeySlot]
    }

    private struct Document: Codable, Sendable {
        let header: Header
        let ciphertext: Data
    }

    private static let format = "lavasec-portable-backup"
    private let document: Document

    /// Only available after structural validation. Never interpret file data as an RP ID.
    public var passkey: Passkey? {
        guard let slot = document.header.slots.last, let id = slot.credentialID,
              let salt = Data(base64Encoded: slot.salt) else { return nil }
        return Passkey(credentialID: id, salt: salt)
    }

    /// Creates a new independent snapshot. A phrase is required even with a passkey.
    public static func seal(
        _ payload: BackupConfigurationPayload, phrase: String,
        passkey: (credential: Passkey, output: Data)? = nil
    ) throws -> Data {
        if let passkey {
            guard passkey.output.count == 32, passkey.credential.salt.count == 32,
                  validHandle(passkey.credential.credentialID) else { throw Failure.invalidFile }
        }
        let plaintext = try encoder().encode(payload)
        // Even an empty header cannot fit more than this many bytes after Base64
        // expansion and the GCM nonce/tag. Reject before PBKDF2 or encryption.
        guard plaintext.count <= maximumBytes / 4 * 3 - 28 else { throw Failure.tooLarge }
        return try ZeroKnowledgeBackupEnvelope.sealFile(plaintext, phrase: phrase, passkey: passkey)
    }

    private static func validHandle(_ id: String) -> Bool {
        guard (1...1364).contains(id.utf8.count) else { return false }
        let base64 = id.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = base64 + String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let decoded = Data(base64Encoded: padded), (1...1023).contains(decoded.count) else { return false }
        return decoded.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") == id
    }

    fileprivate static func encode(
        plaintext: Data, key: Data, slots: [ZeroKnowledgeBackupKeySlot]
    ) throws -> Data {
        let header = Header(format: format, version: 2, slots: slots)
        let framing = try encoder().encode(Document(header: header, ciphertext: Data())).count
        guard framing + 4 * ((plaintext.count + 28 + 2) / 3) <= maximumBytes else { throw Failure.tooLarge }
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key),
                                      authenticating: encoder().encode(header))
        guard let ciphertext = sealed.combined else { throw Failure.invalidFile }
        let data = try encoder().encode(Document(header: header, ciphertext: ciphertext))
        _ = try PortableBackupFile(data: data)
        return data
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// Reads a bounded stream even when a file provider reports no size or an incorrect size.
    public static func read(from handle: FileHandle) throws -> Self {
        var bytes = Data()
        while let chunk = try handle.read(upToCount: min(65536, maximumBytes + 1 - bytes.count)), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= maximumBytes else { throw Failure.tooLarge }
        }
        return try Self(data: bytes)
    }

    /// Checks framing, slot order, sizes and fixed work factors before any unlock work.
    public init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw Failure.tooLarge }
        let value = try JSONDecoder().decode(Document.self, from: data)
        let header = value.header
        guard header.format == Self.format else { throw Failure.invalidFile }
        guard header.version == 2 else { throw Failure.unsupportedVersion }
        guard value.ciphertext.count > 28, (1...2).contains(header.slots.count),
              try Self.encoder().encode(value) == data else { throw Failure.invalidFile }
        for (index, slot) in header.slots.enumerated() {
            guard Data(base64Encoded: slot.wrappedKey)?.count == 60,
                  let salt = Data(base64Encoded: slot.salt) else { throw Failure.invalidFile }
            if index == 0 {
                guard slot.kind == .recoveryPhrase, slot.kdf == "PBKDF2-HMAC-SHA256",
                      slot.iterations == ZeroKnowledgeBackupEnvelope.defaultPasswordIterations,
                      salt.count == 16, slot.credentialID == nil else { throw Failure.invalidFile }
            } else {
                guard slot.kind == .passkey, slot.kdf == "HKDF-SHA256", slot.iterations == 0,
                      salt.count == 32, let id = slot.credentialID, Self.validHandle(id) else { throw Failure.invalidFile }
            }
        }
        document = value
    }

    /// Decrypts offline with the saved eight words. This never contacts the provider.
    public func unlock(phrase: String) throws -> BackupConfigurationPayload {
        let words = BackupRecoveryPhrase.words(from: phrase)
        guard words.count == BackupRecoveryPhrase.wordCount else { throw Failure.invalidFile }
        let key = try ZeroKnowledgeBackupEnvelope.fileKey(slot: document.header.slots[0],
            phrase: BackupRecoveryPhrase.phrase(from: words))
        return try open(key)
    }

    /// Decrypts using the matching credential's assertion output.
    public func unlock(prfOutput: Data) throws -> BackupConfigurationPayload {
        guard passkey != nil, prfOutput.count == 32 else { throw Failure.invalidFile }
        return try open(ZeroKnowledgeBackupEnvelope.fileKey(slot: document.header.slots[1], output: prfOutput))
    }

    private func open(_ key: Data) throws -> BackupConfigurationPayload {
        let plaintext = try AES.GCM.open(AES.GCM.SealedBox(combined: document.ciphertext),
                                         using: SymmetricKey(data: key),
                                         authenticating: Self.encoder().encode(document.header))
        return try JSONDecoder().decode(BackupConfigurationPayload.self, from: plaintext)
    }
}

extension ZeroKnowledgeBackupEnvelope {
    fileprivate static func sealFile(
        _ plaintext: Data, phrase: String,
        passkey: (credential: PortableBackupFile.Passkey, output: Data)?
    ) throws -> Data {
        let words = BackupRecoveryPhrase.words(from: phrase)
        guard words.count == BackupRecoveryPhrase.wordCount else { throw PortableBackupFile.Failure.invalidFile }
        let key = try randomData(byteCount: 32)
        var slots = [try makeKeySlot(kind: .recoveryPhrase, secret: BackupRecoveryPhrase.phrase(from: words),
                                     rawPayloadKey: key, iterations: defaultPasswordIterations)]
        if let passkey {
            slots.append(try makePRFKeySlot(rawPayloadKey: key, prfOutput: passkey.output,
                                            salt: passkey.credential.salt, credentialID: passkey.credential.credentialID))
        }
        return try PortableBackupFile.encode(plaintext: plaintext, key: key, slots: slots)
    }

    fileprivate static func fileKey(slot: ZeroKnowledgeBackupKeySlot, phrase: String) throws -> Data {
        guard let salt = Data(base64Encoded: slot.salt), let box = Data(base64Encoded: slot.wrappedKey)
        else { throw PortableBackupFile.Failure.invalidFile }
        let key = try deriveKey(secret: phrase, salt: salt, iterations: slot.iterations)
        return try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: key)
    }

    fileprivate static func fileKey(slot: ZeroKnowledgeBackupKeySlot, output: Data) throws -> Data {
        guard let salt = Data(base64Encoded: slot.salt), let box = Data(base64Encoded: slot.wrappedKey)
        else { throw PortableBackupFile.Failure.invalidFile }
        return try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: derivePRFKey(prfOutput: output, salt: salt))
    }
}
