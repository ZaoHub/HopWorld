import Foundation

public struct PluginVersion: Codable, Comparable, Sendable {
    public let rawValue: String
    private let core: [String]
    private let prerelease: [String]

    public init?(_ value: String) {
        guard value.utf8.count <= 120,
              let match = value.range(of: #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$"#,
                                      options: .regularExpression),
              match == value.startIndex..<value.endIndex else { return nil }
        let version = value.split(separator: "+", maxSplits: 1)[0].split(separator: "-", maxSplits: 1)
        let identifiers = version.count == 2 ? version[1].split(separator: ".").map(String.init) : []
        guard identifiers.allSatisfy({ !$0.allSatisfy(\.isNumber) || $0.count == 1 || !$0.hasPrefix("0") }) else { return nil }
        rawValue = value
        core = version[0].split(separator: ".").map(String.init)
        prerelease = identifiers
    }

    public var isStable: Bool { prerelease.isEmpty }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let version = Self(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid SemVer")
        }
        self = version
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.core == rhs.core && lhs.prerelease == rhs.prerelease
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        for (a, b) in zip(lhs.core, rhs.core) where a != b { return numberLess(a, b) }
        if lhs.isStable || rhs.isStable { return !lhs.isStable && rhs.isStable }
        for (a, b) in zip(lhs.prerelease, rhs.prerelease) where a != b {
            let aNumber = a.allSatisfy(\.isNumber)
            let bNumber = b.allSatisfy(\.isNumber)
            if aNumber && bNumber { return numberLess(a, b) }
            if aNumber != bNumber { return aNumber }
            return a < b
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }

    private static func numberLess(_ a: String, _ b: String) -> Bool {
        a.count == b.count ? a < b : a.count < b.count
    }
}

public enum PluginPermission: String, Codable, CaseIterable, Hashable, Sendable {
    case connectionEvents = "connection.events.read"
    case egress = "network.egress.read"
    case location = "location.read"
    case browserTest = "browser.test"
    case timezone = "timezone.write"
    case locationTest = "location.test"
    case diagnostics = "diagnostics.export"
    case exchangeNetwork = "exchange.network"
    case exchangeStorage = "exchange.secure_storage"
    case registerNodes = "nodes.register"
    case requestConnections = "connections.request"
    case registerUI = "ui.register"
}

public struct PluginManifest: Codable, Equatable, Sendable {
    public struct Platform: Codable, Equatable, Sendable {
        public let os: String
        public let architectures: [String]
        public let minOS: String
    }

    public let schemaVersion: Int
    public let id: String
    public let name: String
    public let version: PluginVersion
    public let apiMajor: Int
    public let apiMinor: Int
    public let platforms: [Platform]
    public let permissions: Set<PluginPermission>
    public let capabilities: [String]
    public let requiredHostCapabilities: Set<String>?
    public let uiRoutes: [String]
    public let entrypoint: String
    public let publisher: String
    public let releaseChannel: String
    public let minimumHostVersion: PluginVersion
    public let maximumTestedHostVersion: PluginVersion
    public let signingKeyID: String
    public let appleTeamID: String
    public let assetSHA256: [String: String]
    public let releaseNotes: String?
    public let revokedVersions: [PluginVersion]?
}

public enum PluginErrorCode: String, Codable, Sendable {
    case unsupportedAPI = "UNSUPPORTED_API"
    case permissionDenied = "PERMISSION_DENIED"
    case userApprovalRequired = "USER_APPROVAL_REQUIRED"
    case invalidArgument = "INVALID_ARGUMENT"
    case revisionConflict = "REVISION_CONFLICT"
    case busy = "BUSY"
    case timeout = "TIMEOUT"
    case hostTooOld = "HOST_TOO_OLD"
    case missingCapability = "MISSING_CAPABILITY"
    case unsupportedPlatform = "UNSUPPORTED_PLATFORM"
    case signatureInvalid = "SIGNATURE_INVALID"
    case recoveryRequired = "RECOVERY_REQUIRED"
    case internalError = "INTERNAL_ERROR"
    case staleGeneration = "STALE_GENERATION"
}

public struct PluginFailure: Codable, LocalizedError, Sendable {
    public let code: PluginErrorCode
    public let messageKey: String
    public let retryable: Bool
    public let correlationId: UUID

    public init(_ code: PluginErrorCode, retryable: Bool = false, correlationId: UUID = UUID()) {
        self.code = code
        self.messageKey = code.rawValue
        self.retryable = retryable
        self.correlationId = correlationId
    }

    public var errorDescription: String? { code.rawValue }
}

public enum PluginMethod: String, Codable, Sendable {
    case negotiate, getStatus, start, stop, applyConfig, getSnapshot, restore, revokePermission, prepareUpdate
    case connectionEvent, evaluate
}

public struct PluginHandshake: Codable, Sendable {
    public let apiMajor: Int
    public let apiMinor: Int
    public let hostVersion: PluginVersion
    public let nonce: UUID

    public let hostCapabilities: Set<String>

    public init(hostVersion: PluginVersion, nonce: UUID = UUID(), hostCapabilities: Set<String> = []) {
        self.hostCapabilities = hostCapabilities
        self.apiMajor = PluginWire.apiMajor
        self.apiMinor = PluginWire.apiMinor
        self.hostVersion = hostVersion
        self.nonce = nonce
    }
}

public struct PluginCapabilities: Codable, Sendable {
    public let pluginID: String
    public let pluginVersion: PluginVersion
    public let negotiatedMinor: Int
    public let capabilities: [String]
    public let nonce: UUID
}

public struct PluginRequest: Codable, Sendable {
    public let schemaVersion: Int
    public let requestId: UUID
    public let method: PluginMethod
    public let operationId: UUID?
    public var handshake: PluginHandshake?
    public var configRevision: UInt64?
    public var inputs: [String: String]?
    public var patch: [String: String]?
    public var reason: String?
    public var permissionId: PluginPermission?
    public var targetVersion: PluginVersion?
    public var event: PluginConnectionEvent?

    public init(_ method: PluginMethod, operationId: UUID? = nil) {
        self.schemaVersion = PluginWire.schemaVersion
        self.requestId = UUID()
        self.method = method
        self.operationId = operationId
    }
}

public struct PluginReply: Codable, Sendable {
    public let schemaVersion: Int
    public let requestId: UUID
    public var failure: PluginFailure?
    public var negotiated: PluginCapabilities?
    public var accepted: Bool?
    public var running: Bool?
    public var recoveryComplete: Bool?
    public var decision: String?
    public var snapshot: PluginSnapshot?

    public init(requestId: UUID) {
        self.schemaVersion = PluginWire.schemaVersion
        self.requestId = requestId
    }
}

public struct PluginSnapshot: Codable, Sendable {
    public let revision: UInt64
    public let generatedAt: Date
    public let values: [String: String]
}

public enum PluginRouteScope: String, Codable, Sendable {
    case defaultTunnel, explicitProxyRoute, directByPolicy, unknown
}

public enum PluginConnectionEventType: String, Codable, Sendable {
    case connectionStarting = "ConnectionStarting"
    case connectionEstablished = "ConnectionEstablished"
    case connectionLost = "ConnectionLost"
    case connectionDisconnected = "ConnectionDisconnected"
    case nodeSwitchStarting = "NodeSwitchStarting"
    case nodeSwitchCommitted = "NodeSwitchCommitted"
    case egressObserved = "EgressObserved"
    case routePolicyChanged = "RoutePolicyChanged"
    case networkChanged = "NetworkChanged"
    case systemWake = "SystemWake"
    case permissionChanged = "PermissionChanged"
    case hostStopping = "HostStopping"
}

public struct PluginEgress: Codable, Equatable, Sendable {
    public let id: UUID
    public let ip: String
    public let family: String
    public let country: String?
    public let countryCode: String?
    public let city: String?
    public let region: String?
    public let latitude: Double?
    public let longitude: Double?
    public let observedAt: Date

    public init(ip: String, family: String, country: String?, city: String?, observedAt: Date,
                region: String? = nil, latitude: Double? = nil, longitude: Double? = nil,
                countryCode: String? = nil, id: UUID = UUID()) {
        self.id = id
        self.ip = ip
        self.family = family
        self.country = country
        self.countryCode = countryCode
        self.city = city
        self.region = region
        self.latitude = latitude
        self.longitude = longitude
        self.observedAt = observedAt
    }
}

public struct PluginConnectionSnapshot: Codable, Equatable, Sendable {
    public let sessionId: UUID
    public let generation: UInt64
    public let sequence: UInt64
    public let connectionState: String
    public let routeScope: PluginRouteScope
    public let opaqueNodeId: UUID?
    public let routePolicyRevision: UInt64
    public let observedAt: Date
    public let supportedFamilies: [String]
    public let observations: [PluginEgress]

    public init(sessionId: UUID, generation: UInt64, sequence: UInt64, connectionState: String,
                routeScope: PluginRouteScope, opaqueNodeId: UUID?, routePolicyRevision: UInt64,
                observedAt: Date, supportedFamilies: [String], observations: [PluginEgress]) {
        self.sessionId = sessionId
        self.generation = generation
        self.sequence = sequence
        self.connectionState = connectionState
        self.routeScope = routeScope
        self.opaqueNodeId = opaqueNodeId
        self.routePolicyRevision = routePolicyRevision
        self.observedAt = observedAt
        self.supportedFamilies = supportedFamilies
        self.observations = observations
    }
}

public struct PluginApplicationRoute: Codable, Equatable, Sendable {
    public enum Judgment: String, Codable, Sendable {
        case selectionRequired, pendingSave, pendingCapture, unrecognized, directByPolicy, matched, unavailable
    }

    public let applicationRef: String?
    public let captureMode: String?
    public let judgment: Judgment
    public let observationIds: [UUID]
    public let sessionId: UUID
    public let generation: UInt64
    public let routePolicyRevision: UInt64

    public init(applicationRef: String?, captureMode: String?, judgment: Judgment, observationIds: [UUID],
                sessionId: UUID, generation: UInt64, routePolicyRevision: UInt64) {
        self.applicationRef = applicationRef
        self.captureMode = captureMode
        self.judgment = judgment
        self.observationIds = observationIds
        self.sessionId = sessionId
        self.generation = generation
        self.routePolicyRevision = routePolicyRevision
    }
}

/// Optional, capability-gated regional evidence. No independent exit IPs, app names or paths.
public struct PluginRegionContext: Codable, Sendable {
    public struct Sample: Codable, Sendable {
        public let id: UUID
        public let applicationRef: String
        public let countryCode: String?
        public let timeZone: String?
        public let latitude: Double?
        public let longitude: Double?
        public let observedAt: Date
        public let family: String?
        public let country: String?
        public let region: String?
        public let city: String?

        public init(id: UUID, applicationRef: String, countryCode: String?, timeZone: String?,
                    latitude: Double?, longitude: Double?, observedAt: Date, family: String? = nil,
                    country: String? = nil, region: String? = nil, city: String? = nil) {
            self.family = family
            self.country = country
            self.region = region
            self.city = city
            self.id = id
            self.applicationRef = applicationRef
            self.countryCode = countryCode
            self.timeZone = timeZone
            self.latitude = latitude
            self.longitude = longitude
            self.observedAt = observedAt
        }
    }

    public let mainTimeZones: [UUID: String]
    /// nil when no comparison was requested. An empty list is a completed comparison.
    public let independent: [Sample]?
    /// Only the matched, selected routes. Never use the Mac comparison set as authorization.
    public let routes: [Sample]?
    public init(mainTimeZones: [UUID: String], independent: [Sample]? = nil, routes: [Sample]? = nil) {
        self.routes = routes
        self.mainTimeZones = mainTimeZones
        self.independent = independent
    }
}

public struct PluginConnectionEvent: Codable, Sendable {
    public let schemaVersion: Int
    public let eventId: UUID
    public let type: PluginConnectionEventType
    public let sessionId: UUID
    public let generation: UInt64
    public let sequence: UInt64
    public let observedAt: Date
    public let payload: PluginConnectionSnapshot
    public let applicationRoute: PluginApplicationRoute?
    public let regionContext: PluginRegionContext?

    public init(type: PluginConnectionEventType, payload: PluginConnectionSnapshot,
                applicationRoute: PluginApplicationRoute? = nil, regionContext: PluginRegionContext? = nil) {
        self.schemaVersion = PluginWire.schemaVersion
        self.eventId = UUID()
        self.type = type
        self.sessionId = payload.sessionId
        self.generation = payload.generation
        self.sequence = payload.sequence
        self.observedAt = payload.observedAt
        self.payload = payload
        self.applicationRoute = applicationRoute
        self.regionContext = regionContext
    }
}

public enum PluginWire {
    public static let schemaVersion = 1
    public static let apiMajor = 1
    public static let apiMinor = 0
    public static let maxMessageSize = 256 * 1024

    public static func frame<T: Encodable>(_ message: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let body = try encoder.encode(message)
        guard body.count <= maxMessageSize else { throw PluginFailure(.invalidArgument) }
        var length = UInt32(body.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(body)
        return frame
    }

    public static func length(_ header: Data) throws -> Int {
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard header.count == 4, (1...maxMessageSize).contains(length) else {
            throw PluginFailure(.invalidArgument)
        }
        return length
    }

    public static func decode<T: Decodable>(_ type: T.Type, body: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: body)
    }
}

/// A plugin can describe text and ordering for host-registered controls. No executable UI.
public struct PluginPanelDescriptor: Codable, Equatable, Sendable {
    public static let capability = "ui.panels.v1"
    public let id: String
    public let kind: String
    public let title: String
    public let help: String
    public let options: [String]?
    public init(id: String, kind: String, title: String, help: String = "", options: [String]? = nil) {
        self.options = options
        self.id = id
        self.kind = kind
        self.title = title
        self.help = help
    }
}
