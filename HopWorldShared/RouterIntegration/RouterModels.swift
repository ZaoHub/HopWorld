import Darwin
import Foundation

enum RouterRouteMode: String, Codable, Sendable {
    case routerGateway = "router_gateway"
    case clientDirect = "client_direct"
}

struct RouterCapabilities: Codable, Equatable, Sendable {
    let platform: String
    let osVersion: String
    let appVersion: String
    let features: [String]

    enum CodingKeys: String, CodingKey {
        case platform, features
        case osVersion = "os_version"
        case appVersion = "app_version"
    }
}

struct RouterEnrollmentResponse: Codable, Equatable, Sendable {
    let deviceID: String
    let accessToken: String
    let expiresAt: Date
    let allowedModes: [RouterRouteMode]

    enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case accessToken = "access_token"
        case expiresAt = "expires_at"
        case allowedModes = "allowed_modes"
    }
}

struct RouterDevice: Decodable, Equatable, Sendable {
    let deviceID: String
    let name: String?
    let status: String?
    let allowedModes: [RouterRouteMode]?
    let schemaVersion: String?

    enum CodingKeys: String, CodingKey {
        case name, status
        case deviceID = "device_id"
        case allowedModes = "allowed_modes"
        case schemaVersion = "schema_version"
    }
}

struct RouterRegion: Decodable, Equatable, Sendable {
    let countryCode: String
    let name: String?
    let availableEgressCount: Int?
    let features: [String]?

    enum CodingKeys: String, CodingKey {
        case name, features
        case countryCode = "country_code"
        case availableEgressCount = "available_egress_count"
    }
}

struct RouterEgressPool: Decodable, Equatable, Sendable {
    let id: String
    let name: String
    let countryCode: String
    let status: String?

    enum CodingKeys: String, CodingKey {
        case id, name, status
        case countryCode = "country_code"
    }
}

struct RouterSelection: Codable, Equatable, Sendable {
    let countryCode: String?
    let egressPoolID: String?
    let nodeID: String?

    enum CodingKeys: String, CodingKey {
        case countryCode = "country_code"
        case egressPoolID = "egress_pool_id"
        case nodeID = "node_id"
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(countryCode, forKey: .countryCode)
        try values.encode(egressPoolID, forKey: .egressPoolID)
        try values.encode(nodeID, forKey: .nodeID)
    }

    var hasValidFields: Bool {
        RouterWireValue.isCountryCode(countryCode)
            && egressPoolID.map(RouterWireValue.isID) != false
            && nodeID.map(RouterWireValue.isID) != false
    }
}

struct RouterPolicy: Codable, Equatable, Sendable {
    static let supportedSchema = "HW-NET-1"

    enum Fallback: String, Codable, Sendable {
        case block
        case sameRegion = "same_region"
        case allowOtherRegion = "allow_other_region"
    }

    struct Assignment: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case l3Tunnel = "l3_tunnel"
            case logicalIdentity = "logical_identity"
        }

        let kind: Kind
        let networkID: String?
        let ipv4: String?
        let ipv6: String?
        let gatewayIPv4: String?

        enum CodingKeys: String, CodingKey {
            case kind, ipv4, ipv6
            case networkID = "network_id"
            case gatewayIPv4 = "gateway_ipv4"
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(kind, forKey: .kind)
            try values.encode(networkID, forKey: .networkID)
            try values.encode(ipv4, forKey: .ipv4)
            try values.encode(ipv6, forKey: .ipv6)
            try values.encode(gatewayIPv4, forKey: .gatewayIPv4)
        }

        var hasValidFields: Bool {
            guard networkID.map(RouterWireValue.isID) != false else { return false }
            switch kind {
            case .logicalIdentity:
                return ipv4 == nil && ipv6 == nil && gatewayIPv4 == nil
            case .l3Tunnel:
                return networkID != nil && (ipv4 != nil || ipv6 != nil)
                    && ipv4.map { RouterWireValue.isCIDR($0, family: AF_INET) } != false
                    && ipv6.map { RouterWireValue.isCIDR($0, family: AF_INET6) } != false
                    && gatewayIPv4.map { ipv4 != nil && RouterWireValue.isIP($0, family: AF_INET) } != false
            }
        }
    }

    struct DNS: Codable, Equatable, Sendable {
        enum Mode: String, Codable, Sendable {
            case tunnelOnly = "tunnel_only"
        }

        let mode: Mode
        let resolvers: [String]
        let blockOutsideTunnel: Bool

        enum CodingKeys: String, CodingKey, CaseIterable {
            case mode, resolvers
            case blockOutsideTunnel = "block_outside_tunnel"
        }
    }

    struct Security: Codable, Equatable, Sendable {
        let killSwitch: Bool
        let blockIPv6IfUnsupported: Bool
        let allowDirectFallback: Bool

        enum CodingKeys: String, CodingKey, CaseIterable {
            case killSwitch = "kill_switch"
            case blockIPv6IfUnsupported = "block_ipv6_if_unsupported"
            case allowDirectFallback = "allow_direct_fallback"
        }
    }

    let schemaVersion: String
    let policyID: String
    let revision: Int
    let issuedAt: Date
    let expiresAt: Date
    let deviceID: String
    let routeMode: RouterRouteMode
    let assignment: Assignment
    let selection: RouterSelection
    let fallback: Fallback
    let dns: DNS
    let security: Security
    let requiredFeatures: [String]

    enum CodingKeys: String, CodingKey {
        case revision, assignment, selection, fallback, dns, security
        case schemaVersion = "schema_version"
        case policyID = "policy_id"
        case issuedAt = "issued_at"
        case expiresAt = "expires_at"
        case deviceID = "device_id"
        case routeMode = "route_mode"
        case requiredFeatures = "required_features"
    }
}

extension RouterPolicy {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(String.self, forKey: .schemaVersion)
        guard schemaVersion == Self.supportedSchema else { throw RouterError.unsupportedSchema }
        policyID = try values.decode(String.self, forKey: .policyID)
        revision = try values.decode(Int.self, forKey: .revision)
        issuedAt = try values.decode(Date.self, forKey: .issuedAt)
        expiresAt = try values.decode(Date.self, forKey: .expiresAt)
        deviceID = try values.decode(String.self, forKey: .deviceID)
        routeMode = try values.decode(RouterRouteMode.self, forKey: .routeMode)
        assignment = try values.decode(Assignment.self, forKey: .assignment)
        selection = try values.decode(RouterSelection.self, forKey: .selection)
        fallback = try values.decode(Fallback.self, forKey: .fallback)
        dns = try values.decode(DNS.self, forKey: .dns)
        security = try values.decode(Security.self, forKey: .security)
        requiredFeatures = try values.decode([String].self, forKey: .requiredFeatures)
        guard RouterWireValue.isID(policyID), RouterWireValue.isID(deviceID), revision >= 0,
              expiresAt > issuedAt, assignment.hasValidFields, selection.hasValidFields,
              routeMode != .clientDirect || assignment.kind == .logicalIdentity,
              requiredFeatures.allSatisfy(RouterWireValue.isID),
              Set(requiredFeatures).count == requiredFeatures.count else {
            throw RouterError.invalidResponse
        }
    }
}

extension RouterPolicy.DNS {
    init(from decoder: Decoder) throws {
        try RouterWireValue.rejectUnknownKeys(in: decoder, known: CodingKeys.allCases)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let dnsMode = try values.decode(String.self, forKey: .mode)
        guard let mode = Mode(rawValue: dnsMode) else { throw RouterError.capabilityUnsupported }
        self.mode = mode
        resolvers = try values.decode([String].self, forKey: .resolvers)
        blockOutsideTunnel = try values.decode(Bool.self, forKey: .blockOutsideTunnel)
        guard !resolvers.isEmpty, resolvers.allSatisfy({ RouterWireValue.isIP($0) }) else {
            throw RouterError.invalidResponse
        }
    }
}

extension RouterPolicy.Security {
    init(from decoder: Decoder) throws {
        try RouterWireValue.rejectUnknownKeys(in: decoder, known: CodingKeys.allCases)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        killSwitch = try values.decode(Bool.self, forKey: .killSwitch)
        blockIPv6IfUnsupported = try values.decode(Bool.self, forKey: .blockIPv6IfUnsupported)
        allowDirectFallback = try values.decode(Bool.self, forKey: .allowDirectFallback)
    }
}

struct RouterEgressDiagnostic: Decodable, Equatable, Sendable {
    let requestID: String?
    let desiredCountry: String?
    let verifiedExitCountry: String?
    let verifiedExitIPv4: String?
    let verifiedExitIPv6: String?
    let verifiedAt: Date?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case desiredCountry = "desired_country"
        case verifiedExitCountry = "verified_exit_country"
        case verifiedExitIPv4 = "verified_exit_ipv4"
        case verifiedExitIPv6 = "verified_exit_ipv6"
        case verifiedAt = "verified_at"
    }
}

enum RouterPolicyResponse: Equatable, Sendable {
    case notModified
    case updated(RouterPolicy, etag: String?)
}

enum RouterWireValue {
    private static let countryCodes: Set<String> = {
        #if os(iOS)
        if #available(iOS 16, *) {
            return Set(Locale.Region.isoRegions.map(\.identifier))
        }
        return Set(Locale.isoRegionCodes)
        #else
        return Set(Locale.Region.isoRegions.map(\.identifier))
        #endif
    }()

    private struct Field: CodingKey {
        let stringValue: String
        let intValue: Int? = nil

        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    static func rejectUnknownKeys<Key: CodingKey>(in decoder: Decoder, known: [Key]) throws {
        let values = try decoder.container(keyedBy: Field.self)
        let knownNames = Set(known.map(\.stringValue))
        guard values.allKeys.allSatisfy({ knownNames.contains($0.stringValue) }) else {
            throw RouterError.capabilityUnsupported
        }
    }

    static func isID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 255
            && value.unicodeScalars.allSatisfy { !CharacterSet.whitespacesAndNewlines.contains($0)
                && !CharacterSet.controlCharacters.contains($0) }
    }

    static func isCountryCode(_ value: String?) -> Bool {
        guard let value else { return true }
        return value.utf8.count == 2 && countryCodes.contains(value)
    }

    static func isIP(_ value: String, family: Int32? = nil) -> Bool {
        guard !value.utf8.contains(0) else { return false }
        if family != AF_INET6 {
            var address = in_addr()
            if inet_pton(AF_INET, value, &address) == 1 { return true }
        }
        if family != AF_INET {
            var address = in6_addr()
            if inet_pton(AF_INET6, value, &address) == 1 { return true }
        }
        return false
    }

    static func isCIDR(_ value: String, family: Int32) -> Bool {
        let fields = value.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2, let prefix = Int(fields[1]), String(prefix) == fields[1],
              (0...(family == AF_INET ? 32 : 128)).contains(prefix) else { return false }
        return isIP(String(fields[0]), family: family)
    }
}
