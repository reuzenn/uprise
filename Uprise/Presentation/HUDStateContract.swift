import CoreGraphics
import Darwin
import Foundation
import os
#if canImport(CoreControl)
import CoreControl
#endif

/// Operating safety profile: Normal asks confirmation for shell/MCP/system changes;
/// Turbo automates safe work while keeping the Swift-hardcoded deletion lock permanently active.
public enum ExecutionProfile: String, Codable, Sendable, CaseIterable {
    case normal = "Normal Mod"
    case turbo = "Turbo Mod"
}

/// Channel through which a guarded action was requested.
public enum GuardedActionChannel: String, Codable, Sendable, Equatable {
    case shell
    case guiFinder
    case mcp
    case systemChange
}

/// Exact file/folder target metadata displayed in the HUD approval card before any deletion.
public struct DestructiveTargetInfo: Codable, Sendable, Equatable, Hashable {
    public let fullPath: String
    public let byteSize: Int64?
    public let isDirectory: Bool
    public let existsOnDisk: Bool

    public init(
        fullPath: String,
        byteSize: Int64?,
        isDirectory: Bool,
        existsOnDisk: Bool
    ) {
        self.fullPath = fullPath
        self.byteSize = byteSize
        self.isDirectory = isDirectory
        self.existsOnDisk = existsOnDisk
    }

    public var formattedByteSize: String {
        guard let bytes = byteSize else { return "Boyut bilinmiyor" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// Interactive approval card payload rendered by FloatingStatusPanel or external DynaMac HUD.
public struct ApprovalRequest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let summary: String
    public let channel: GuardedActionChannel
    public let isDestructive: Bool
    public let destructiveTargets: [DestructiveTargetInfo]
    public let defaultQuarantinePolicy: String
    public let allowPermanentDeleteOption: Bool
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        summary: String,
        channel: GuardedActionChannel,
        isDestructive: Bool,
        destructiveTargets: [DestructiveTargetInfo] = [],
        defaultQuarantinePolicy: String = "macOS Çöp Kutusu / ~/.uprise/quarantine",
        allowPermanentDeleteOption: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.channel = channel
        self.isDestructive = isDestructive
        self.destructiveTargets = destructiveTargets
        self.defaultQuarantinePolicy = defaultQuarantinePolicy
        self.allowPermanentDeleteOption = allowPermanentDeleteOption
        self.createdAt = createdAt
    }
}

/// UI-independent HUD state contract published by the Uprise core.
/// Consumed either by external DynaMac notch app over `/tmp/uprise_hud.sock` or by local FloatingStatusPanel.
public enum UpriseHUDState: Codable, Sendable, Equatable {
    case idle
    case listening(level: Float)
    case shortStatus(String)
    case projectProgress(step: Int, total: Int, label: String)
    case longNote(title: String, markdown: String)
    case awaitingApproval(ApprovalRequest)
    case paused(checkpointSummary: String)

    /// Determines whether local FloatingStatusPanel should render as a compact pill (`ignoresMouseEvents = true`)
    /// or expand into an interactive scrollable card (`ignoresMouseEvents = false` within panel bounds).
    public var requiresExpandedInteractiveCard: Bool {
        switch self {
        case .idle, .listening, .projectProgress:
            return false
        case .shortStatus(let text):
            return text.count > 120 || text.contains("\n")
        case .longNote, .awaitingApproval, .paused:
            return true
        }
    }
}

/// Normalized 0...1000 annotation primitives rendered by AnnotationCanvasWindow.
public enum OverlayPrimitive: Codable, Sendable, Equatable {
    case circle(center: NormalizedPoint, radiusNormalized: Double, colorHex: String, label: String?)
    case box(rect: NormalizedRect, colorHex: String, label: String?)
    case arrow(from: NormalizedPoint, to: NormalizedPoint, colorHex: String, label: String?)
    case label(at: NormalizedPoint, text: String, colorHex: String)
    case virtualCursor(at: NormalizedPoint, colorHex: String)
}

/// Command sent to the full-screen click-through AnnotationCanvasWindow.
public struct OverlayDrawingCommand: Codable, Sendable, Equatable {
    public let id: String
    public let primitives: [OverlayPrimitive]
    public let clearExisting: Bool
    public let durationSeconds: TimeInterval?

    public init(
        id: String = UUID().uuidString,
        primitives: [OverlayPrimitive],
        clearExisting: Bool = false,
        durationSeconds: TimeInterval? = 6.0
    ) {
        self.id = id
        self.primitives = primitives
        self.clearExisting = clearExisting
        self.durationSeconds = durationSeconds
    }
}

/// JSON wire envelope sent over `/tmp/uprise_hud.sock` and DistributedNotificationCenter for DynaMac integration.
public struct HUDWireEnvelope: Codable, Sendable, Equatable {
    public let source: String
    public let timestamp: Date
    public let state: UpriseHUDState

    public init(source: String = "com.uprise.app", timestamp: Date = Date(), state: UpriseHUDState) {
        self.source = source
        self.timestamp = timestamp
        self.state = state
    }
}

/// Bridges `UpriseHUDState` to external notch HUDs (DynaMac) over a POSIX Unix Domain Socket
/// (`/tmp/uprise_hud.sock`) + `DistributedNotificationCenter`, automatically hiding the local
/// `FloatingStatusPanel` whenever DynaMac is actively connected and restoring it immediately if DynaMac disconnects.
public final class HUDStateBridge: @unchecked Sendable {
    public static let defaultSocketPath = "/tmp/uprise_hud.sock"
    public static let stateNotificationName = Notification.Name("com.uprise.hud.stateChanged")
    public static let dynaMacHeartbeatNotificationName = Notification.Name("com.dynamac.hud.heartbeat")
    public static let overlayNotificationName = Notification.Name("com.uprise.overlay.draw")

    private struct SharedState: Sendable {
        var currentState: UpriseHUDState = .idle
        var connectedClientFDs: [Int32] = []
        var serverFD: Int32 = -1
        var isRunning: Bool = false
        var lastDynaMacHeartbeat: Date?
        var localStateListener: (@Sendable (UpriseHUDState, Bool) -> Void)?
        var overlayListener: (@Sendable (OverlayDrawingCommand) -> Void)?
    }

    public let socketPath: String
    private let lock = OSAllocatedUnfairLock(initialState: SharedState())
    private let ioQueue = DispatchQueue(label: "com.uprise.hud.ipc", qos: .utility)
    private let encoder: JSONEncoder
    private var acceptThread: Thread?
    private var heartbeatObserver: NSObjectProtocol?
    private var overlayObserver: NSObjectProtocol?

    public init(socketPath: String = HUDStateBridge.defaultSocketPath) {
        self.socketPath = socketPath
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
    }

    deinit {
        stop()
    }

    /// Registers a listener for local UI rendering (`state`, `shouldShowLocalPanel`).
    public func setLocalStateListener(_ listener: (@Sendable (UpriseHUDState, Bool) -> Void)?) {
        let (state, showLocal) = lock.withLock { s -> (UpriseHUDState, Bool) in
            s.localStateListener = listener
            return (s.currentState, !Self.isExternalActive(state: s))
        }
        listener?(state, showLocal)
    }

    public func setOverlayListener(_ listener: (@Sendable (OverlayDrawingCommand) -> Void)?) {
        lock.withLock { $0.overlayListener = listener }
    }

    public var currentState: UpriseHUDState {
        lock.withLock { $0.currentState }
    }

    public var isExternalDynaMacActive: Bool {
        lock.withLock { Self.isExternalActive(state: $0) }
    }

    /// Starts the Unix Domain Socket listener (`/tmp/uprise_hud.sock`) and DynaMac DistributedNotification observer.
    @discardableResult
    public func start() -> Bool {
        let alreadyRunning = lock.withLock { $0.isRunning }
        if alreadyRunning { return true }

        // Subscribe to DynaMac DistributedNotification heartbeats.
        heartbeatObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.dynaMacHeartbeatNotificationName,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            let (state, listener) = self.lock.withLock { s -> (UpriseHUDState, (@Sendable (UpriseHUDState, Bool) -> Void)?) in
                s.lastDynaMacHeartbeat = Date()
                return (s.currentState, s.localStateListener)
            }
            listener?(state, false)
        }

        // Subscribe to cross-process overlay drawing commands (e.g. from Uprise --mcp-stdio subprocess).
        overlayObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.overlayNotificationName,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let payload = notification.userInfo?["payload"] as? String,
                  let data = payload.data(using: .utf8),
                  let cmd = try? JSONDecoder().decode(OverlayDrawingCommand.self, from: data) else {
                return
            }
            let listener = self.lock.withLock { $0.overlayListener }
            listener?(cmd)
        }

        // Prepare AF_UNIX stream socket.
        unlink(socketPath)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for i in 0..<pathBytes.count {
                rawBuf[i] = UInt8(bitPattern: pathBytes[i])
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            return false
        }

        // Restrict socket permissions to the local user (0600).
        Darwin.chmod(socketPath, S_IRUSR | S_IWUSR)

        lock.withLock { state in
            state.serverFD = fd
            state.isRunning = true
        }

        let thread = Thread { [weak self] in
            self?.acceptLoop(serverFD: fd)
        }
        thread.name = "com.uprise.hud.unixsocket"
        thread.qualityOfService = .utility
        self.acceptThread = thread
        thread.start()
        return true
    }

    public func stop() {
        if let observer = heartbeatObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            heartbeatObserver = nil
        }
        if let observer = overlayObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            overlayObserver = nil
        }

        let (serverFD, clientFDs) = lock.withLock { state -> (Int32, [Int32]) in
            state.isRunning = false
            let sfd = state.serverFD
            let cfds = state.connectedClientFDs
            state.serverFD = -1
            state.connectedClientFDs.removeAll()
            return (sfd, cfds)
        }

        if serverFD >= 0 {
            Darwin.shutdown(serverFD, SHUT_RDWR)
            Darwin.close(serverFD)
        }
        for cfd in clientFDs {
            Darwin.close(cfd)
        }
        unlink(socketPath)
        acceptThread = nil
    }

    /// Publishes a new HUD state to connected DynaMac clients (over Unix socket + DistributedNotification)
    /// and notifies local FloatingStatusPanel (which auto-hides while DynaMac is connected).
    public func publish(_ state: UpriseHUDState) {
        let (listener, showLocal, clients) = lock.withLock { s -> ((@Sendable (UpriseHUDState, Bool) -> Void)?, Bool, [Int32]) in
            s.currentState = state
            return (s.localStateListener, !Self.isExternalActive(state: s), s.connectedClientFDs)
        }

        listener?(state, showLocal)

        let envelope = HUDWireEnvelope(state: state)
        guard let jsonData = try? encoder.encode(envelope),
              var payloadString = String(data: jsonData, encoding: .utf8) else {
            return
        }
        payloadString.append("\n")
        let wireBytes = Data(payloadString.utf8)

        // Post lightweight distributed notification for listeners preferring NotificationCenter.
        DistributedNotificationCenter.default().postNotificationName(
            Self.stateNotificationName,
            object: nil,
            userInfo: ["payload": payloadString],
            deliverImmediately: true
        )

        if !clients.isEmpty {
            ioQueue.async { [weak self] in
                self?.broadcast(wireBytes, to: clients)
            }
        }
    }

    /// Publishes an overlay drawing command to the full-screen AnnotationCanvasWindow
    /// (and broadcasts via DistributedNotificationCenter when called from headless `--mcp-stdio`).
    public func publishOverlay(_ command: OverlayDrawingCommand) {
        let listener = lock.withLock { $0.overlayListener }
        if let listener {
            listener(command)
        } else if let data = try? encoder.encode(command),
                  let payload = String(data: data, encoding: .utf8) {
            DistributedNotificationCenter.default().postNotificationName(
                Self.overlayNotificationName,
                object: nil,
                userInfo: ["payload": payload],
                deliverImmediately: true
            )
        }
    }

    // MARK: - Private Socket I/O

    private func acceptLoop(serverFD: Int32) {
        while lock.withLock({ $0.isRunning }) {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(serverFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if !lock.withLock({ $0.isRunning }) { break }
                if errno == EINTR { continue }
                usleep(20_000)
                continue
            }

            // Disable SIGPIPE on disconnected client sockets.
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            let (state, listener) = lock.withLock { s -> (UpriseHUDState, (@Sendable (UpriseHUDState, Bool) -> Void)?) in
                s.connectedClientFDs.append(clientFD)
                return (s.currentState, s.localStateListener)
            }

            // Immediately hide local FloatingStatusPanel because external DynaMac client connected.
            listener?(state, false)

            // Push current state snapshot right away.
            if let data = try? encoder.encode(HUDWireEnvelope(state: state)),
               var line = String(data: data, encoding: .utf8) {
                line.append("\n")
                broadcast(Data(line.utf8), to: [clientFD])
            }
        }
    }

    private func broadcast(_ data: Data, to fds: [Int32]) {
        var deadFDs: [Int32] = []
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            for fd in fds {
                let written = Darwin.send(fd, base, data.count, 0)
                if written <= 0 {
                    deadFDs.append(fd)
                }
            }
        }

        guard !deadFDs.isEmpty else { return }
        for fd in deadFDs {
            Darwin.close(fd)
        }

        let deadSet = Set(deadFDs)
        let (state, showLocal, listener) = lock.withLock { s -> (UpriseHUDState, Bool, (@Sendable (UpriseHUDState, Bool) -> Void)?) in
            s.connectedClientFDs.removeAll { deadSet.contains($0) }
            return (s.currentState, !Self.isExternalActive(state: s), s.localStateListener)
        }
        // Automatically bring back FloatingStatusPanel if the last external DynaMac client disconnected.
        listener?(state, showLocal)
    }

    private static func isExternalActive(state: SharedState) -> Bool {
        if !state.connectedClientFDs.isEmpty {
            return true
        }
        if let lastHB = state.lastDynaMacHeartbeat, Date().timeIntervalSince(lastHB) < 5.0 {
            return true
        }
        return false
    }
}
