//
//  CartridgeAddress.swift
//  Bifaci
//
//  The full identity a cartridge is addressed by, and how a REQ names it.
//
//  The relay switch chooses the cartridge every call goes to and names it in
//  the REQ's meta under `targetCartridgeMeta`; the host that receives the REQ
//  removes the name and delivers the call to that cartridge, choosing nothing.
//  (matches Rust `CartridgeAddress` and `TARGET_CARTRIDGE_META`)
//

import Foundation
@preconcurrency import SwiftCBOR
import CapDAG

/// The REQ meta key the switch names the cartridge a call is addressed to
/// under (`CartridgeAddress.toMeta`). Only the switch writes it, and the host
/// that receives the REQ delivers it to that cartridge.
public let targetCartridgeMeta = "target_cartridge"

/// The full identity a cartridge is addressed by: its registry (nil for a dev
/// cartridge), channel, id, version and the SHA-256 of its directory. An id
/// alone does not name one cartridge: two registries, channels or versions may
/// carry it.
public struct CartridgeAddress: Hashable, Sendable, CustomStringConvertible {
    public let registryURL: String?
    public let channel: CartridgeChannel
    public let id: String
    public let version: String
    public let sha256: String

    public init(registryURL: String?, channel: CartridgeChannel, id: String, version: String, sha256: String) {
        self.registryURL = registryURL
        self.channel = channel
        self.id = id
        self.version = version
        self.sha256 = sha256
    }

    /// The address of an installed cartridge record. A record whose channel is
    /// not a known channel is refused, naming it.
    public static func of(_ record: InstalledCartridgeRecord) throws -> CartridgeAddress {
        guard let channel = CartridgeChannel.from(record.channel) else {
            throw CartridgeAddressError.invalid(
                "cartridge '\(record.id)' has an unknown channel '\(record.channel)'")
        }
        return CartridgeAddress(
            registryURL: record.registryURL,
            channel: channel,
            id: record.id,
            version: record.version,
            sha256: record.sha256
        )
    }

    /// Whether this address names the installed cartridge record.
    public func names(_ record: InstalledCartridgeRecord) -> Bool {
        registryURL == record.registryURL
            && channel.asString == record.channel
            && id == record.id
            && version == record.version
            && sha256 == record.sha256
    }

    public var description: String {
        cartridgeAddressText(
            registryURL: registryURL, channel: channel.asString, id: id, version: version, sha256: sha256)
    }

    /// The identity as the REQ meta value under `targetCartridgeMeta`: a map
    /// of its five fields, `registry_url` null for a dev cartridge.
    public func toMeta() -> CBOR {
        .map([
            .utf8String("registry_url"): registryURL.map { .utf8String($0) } ?? .null,
            .utf8String("channel"): .utf8String(channel.asString),
            .utf8String("id"): .utf8String(id),
            .utf8String("version"): .utf8String(version),
            .utf8String("sha256"): .utf8String(sha256),
        ])
    }

    /// Address `req` to this cartridge: its meta names it under
    /// `targetCartridgeMeta`.
    public func stamp(_ req: inout Frame) {
        var meta = req.meta ?? [:]
        meta[targetCartridgeMeta] = toMeta()
        req.meta = meta
    }

    /// The identity a REQ meta value under `targetCartridgeMeta` names.
    /// Anything but a map of exactly the five fields, each of its type, is
    /// refused, naming what is wrong.
    public static func fromMeta(_ value: CBOR) throws -> CartridgeAddress {
        guard case let .map(entries) = value else {
            throw CartridgeAddressError.invalid("'\(targetCartridgeMeta)' is not a map: \(value)")
        }
        let known: Set<String> = ["registry_url", "channel", "id", "version", "sha256"]
        var fields: [String: CBOR] = [:]
        for (key, field) in entries {
            guard case let .utf8String(name) = key else {
                throw CartridgeAddressError.invalid("'\(targetCartridgeMeta)' has a key that is not text: \(key)")
            }
            guard known.contains(name) else {
                throw CartridgeAddressError.invalid("'\(targetCartridgeMeta)' has an unknown field '\(name)'")
            }
            fields[name] = field
        }
        func text(_ name: String) throws -> String {
            guard let field = fields[name] else {
                throw CartridgeAddressError.invalid("'\(targetCartridgeMeta)' has no '\(name)'")
            }
            guard case let .utf8String(s) = field else {
                throw CartridgeAddressError.invalid("'\(targetCartridgeMeta).\(name)' is not text: \(field)")
            }
            return s
        }
        guard let registry = fields["registry_url"] else {
            throw CartridgeAddressError.invalid("'\(targetCartridgeMeta)' has no 'registry_url'")
        }
        let registryURL: String?
        switch registry {
        case .null:
            registryURL = nil
        case let .utf8String(s):
            registryURL = s
        default:
            throw CartridgeAddressError.invalid(
                "'\(targetCartridgeMeta).registry_url' is neither text nor null: \(registry)")
        }
        let channelText = try text("channel")
        guard let channel = CartridgeChannel.from(channelText) else {
            throw CartridgeAddressError.invalid(
                "'\(targetCartridgeMeta).channel': unknown cartridge channel '\(channelText)'")
        }
        return CartridgeAddress(
            registryURL: registryURL,
            channel: channel,
            id: try text("id"),
            version: try text("version"),
            sha256: try text("sha256")
        )
    }
}

/// How an address is written in a message: one form for an address and for
/// the identity of a record that is not one (an attached cartridge's channel
/// is the words its manifest gives).
func cartridgeAddressText(registryURL: String?, channel: String, id: String, version: String, sha256: String) -> String {
    "\(id) \(version) (\(channel), \(registryURL ?? "dev"), sha256 \(sha256))"
}

/// A `targetCartridgeMeta` value that is not an address, or a record that
/// cannot be addressed.
public enum CartridgeAddressError: Error, LocalizedError, Equatable {
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}

/// Remove the address a REQ names from its meta and return it: nil when it
/// names none. A name that is not an address throws, naming what is wrong.
func takeTargetCartridge(_ req: inout Frame) throws -> CartridgeAddress? {
    guard var meta = req.meta, let value = meta.removeValue(forKey: targetCartridgeMeta) else {
        return nil
    }
    req.meta = meta.isEmpty ? nil : meta
    return try CartridgeAddress.fromMeta(value)
}

/// The cartridge a master's identity probe is addressed to: the first of its
/// attached cartridges, in attach order. Every cartridge serves identity, and
/// a cartridge the host refused (twins of one identity among them) is not
/// attached. `nil` when the master has no attached cartridge: it is not
/// probed. A record that cannot be addressed throws, naming it.
/// (matches Rust `identity_probe_target`)
func identityProbeTarget(_ cartridges: [InstalledCartridgeRecord]) throws -> CartridgeAddress? {
    guard let first = cartridges.first(where: { $0.attachmentError == nil }) else {
        return nil
    }
    return try CartridgeAddress.of(first)
}
