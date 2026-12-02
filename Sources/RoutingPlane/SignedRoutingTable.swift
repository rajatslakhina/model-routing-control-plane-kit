import CryptoKit
import Foundation

/// A routing table as it travels over the network: the exact signed bytes plus an Ed25519 signature.
///
/// The signature covers `payload` byte for byte. The client verifies those bytes first and only
/// then decodes them, so there is no re-encoding step that could make two encoders disagree.
public struct SignedRoutingTable: Hashable, Sendable, Codable {
    /// Which trusted public key signed this table. Lets the server rotate keys while old apps
    /// still trust the previous one.
    public let keyID: String
    public let payload: Data
    public let signature: Data

    public init(keyID: String, payload: Data, signature: Data) {
        self.keyID = keyID
        self.payload = payload
        self.signature = signature
    }
}

public enum TableVerificationError: Error, Equatable, Sendable {
    case payloadTooLarge(bytes: Int)
    case unknownKey(String)
    case badSignature
    case malformedPayload
    case invalidTable(RoutingTableError)
}

/// Turns an envelope into a table the client may trust, or throws.
public protocol RoutingTableVerifying: Sendable {
    func verify(_ envelope: SignedRoutingTable) throws(TableVerificationError) -> RoutingTable
}

/// Verifies Ed25519 signatures against a keyring of trusted public keys.
///
/// The app ships only public keys; the private key stays on the routing service.
public struct Ed25519TableVerifier: RoutingTableVerifying {
    /// Raw 32-byte public keys by key ID. Stored as `Data` so the verifier is trivially `Sendable`.
    private let trustedKeys: [String: Data]

    /// Throws if any key is not a valid Curve25519 signing public key.
    public init(trustedKeys: [String: Data]) throws {
        for (_, raw) in trustedKeys {
            _ = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
        }
        self.trustedKeys = trustedKeys
    }

    public func verify(_ envelope: SignedRoutingTable) throws(TableVerificationError) -> RoutingTable {
        guard envelope.payload.count <= RoutingTable.Limits.maxPayloadBytes else {
            throw .payloadTooLarge(bytes: envelope.payload.count)
        }
        guard let raw = trustedKeys[envelope.keyID],
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
            throw .unknownKey(envelope.keyID)
        }
        guard key.isValidSignature(envelope.signature, for: envelope.payload) else {
            throw .badSignature
        }
        // Read the schema first, so a future schema with a different shape reports `unsupportedSchema`
        // rather than a decoding failure.
        guard let header = try? JSONDecoder().decode(SchemaHeader.self, from: envelope.payload) else {
            throw .malformedPayload
        }
        guard header.schema == RoutingTable.supportedSchema else {
            throw .invalidTable(.unsupportedSchema(header.schema))
        }
        let table: RoutingTable
        do {
            table = try JSONDecoder().decode(RoutingTable.self, from: envelope.payload)
        } catch {
            throw .malformedPayload
        }
        do {
            try table.validate()
        } catch let error as RoutingTableError {
            throw .invalidTable(error)
        } catch {
            throw .malformedPayload
        }
        return table
    }
}

private struct SchemaHeader: Decodable {
    let schema: Int
}

/// Server-side helper (also used by tests and the demo's simulated routing service).
public enum RoutingTableSigner {
    /// Encodes `table` with sorted keys and signs the resulting bytes.
    public static func sign(
        _ table: RoutingTable,
        keyID: String,
        with privateKey: Curve25519.Signing.PrivateKey
    ) throws -> SignedRoutingTable {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(table)
        let signature = try privateKey.signature(for: payload)
        return SignedRoutingTable(keyID: keyID, payload: payload, signature: signature)
    }
}
