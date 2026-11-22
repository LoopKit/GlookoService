import Foundation

/// Upload health, and the few alerts it raises. Delays show in the service's own screen. Only three things alert:
/// sign-in is needed, Glooko keeps refusing records, or nothing has reached Glooko for a day while data waits.
public struct GlookoSyncHealth: Codable, Sendable {
    public enum Stream: String, Codable, CaseIterable, Sendable { case insulin, carbs, glucose }
    public struct Progress: Codable, Sendable {
        public var pendingSince: Date?
        public var submittedAt: Date?
        public var awaitingSince: Date?
        public var rejectedSince: Date?
        public init() {}
    }
    public enum Notice: String, CaseIterable, Sendable {
        case authenticationNeeded = "authentication-needed"
        case recordsRejected = "records-rejected"
        case uploadsStalled = "uploads-stalled"
    }
    /// A stream that has been waiting long enough to mention in the status screen.
    public enum Delay: Equatable, Sendable {
        /// Waiting to be sent since this date.
        case notSent(since: Date)
        /// Sent, but Glooko hasn't shown all of it since this date.
        case notConfirmed(since: Date)
    }
    /// Status screen only.
    public static let delayShownAfter: TimeInterval = 60 * 60
    /// Refused records are retried hourly. Alert once a retry has also failed, so a passing refusal stays quiet.
    public static let rejectionAlertAfter: TimeInterval = 2 * 60 * 60
    public static let outageAlertAfter: TimeInterval = 24 * 60 * 60

    public var streams: [String: Progress] = [:]
    public var authenticationRequired: String?
    public var lastAccountVerified: Date?
    public var activeNoticeIDs: Set<String> = []
    /// When data last started waiting with nothing reaching Glooko. Nil while nothing waits.
    public var waitingSince: Date?
    public init() {}

    public mutating func submitted(_ stream: Stream, at date: Date = Date()) {
        var progress = streams[stream.rawValue] ?? .init()
        progress.submittedAt = date
        if progress.awaitingSince == nil { progress.awaitingSince = date }
        streams[stream.rawValue] = progress
    }

    /// Records what is waiting now. `blocked` is a problem that stops sending before anything can wait, such as storage that won't load.
    public mutating func update(pending: Set<Stream>, rejected: Set<Stream> = [], blocked: Bool = false, now: Date = Date()) {
        for stream in Stream.allCases {
            var progress = streams[stream.rawValue] ?? .init()
            if pending.contains(stream) {
                if progress.pendingSince == nil { progress.pendingSince = now }
            } else { progress.pendingSince = nil; progress.awaitingSince = nil }
            if rejected.contains(stream) && pending.contains(stream) {
                if progress.rejectedSince == nil { progress.rejectedSince = now }
            } else { progress.rejectedSince = nil }
            streams[stream.rawValue] = progress
        }
        // A stream whose waiting records are refused alerts on its own, so it doesn't also count as an outage.
        let waiting = blocked || !pending.subtracting(rejected).isEmpty
        if !waiting { waitingSince = nil } else if waitingSince == nil { waitingSince = now }
    }

    public func delay(_ stream: Stream, now: Date = Date()) -> Delay? {
        guard let progress = streams[stream.rawValue], progress.rejectedSince == nil else { return nil }
        if let awaiting = progress.awaitingSince, now.timeIntervalSince(awaiting) >= Self.delayShownAfter { return .notConfirmed(since: awaiting) }
        if let since = progress.pendingSince {
            let reference = max(since, progress.submittedAt ?? since)
            if now.timeIntervalSince(reference) >= Self.delayShownAfter { return .notSent(since: reference) }
        }
        return nil
    }

    /// `lastConfirmed` is the latest time Glooko confirmed anything from any stream.
    public func notices(lastConfirmed: Date?, now: Date = Date()) -> [Notice] {
        if authenticationRequired != nil { return [.authenticationNeeded] }
        var result: [Notice] = []
        if streams.values.contains(where: { $0.rejectedSince.map { now.timeIntervalSince($0) >= Self.rejectionAlertAfter } == true }) {
            result.append(.recordsRejected)
        }
        if let since = waitingSince, now.timeIntervalSince(max(since, lastConfirmed ?? since)) >= Self.outageAlertAfter {
            result.append(.uploadsStalled)
        }
        return result
    }

    public struct Delivery: Sendable {
        public var issue: [Notice]
        public var retract: Set<String>
    }
    /// Issues each alert once while it holds, and retracts it, or any alert from an earlier build, once it stops.
    public mutating func notifications(pending: Set<Stream>, rejected: Set<Stream> = [], blocked: Bool = false, lastConfirmed: Date?,
                                       canDeliver: Bool, now: Date = Date()) -> Delivery {
        update(pending: pending, rejected: rejected, blocked: blocked, now: now)
        let desired = notices(lastConfirmed: lastConfirmed, now: now)
        guard canDeliver else { return .init(issue: [], retract: []) }
        let next = Set(desired.map(\.rawValue)), prior = activeNoticeIDs
        activeNoticeIDs = next
        return .init(issue: desired.filter { !prior.contains($0.rawValue) }, retract: prior.subtracting(next))
    }

    /// Alerts earlier builds raised. A first evaluation retracts any still active, and removing the service retracts them all.
    public static let retiredNoticeIDs: Set<String> =
        Set(["uploads-paused"] + Stream.allCases.flatMap { ["submission-overdue-" + $0.rawValue, "confirmation-overdue-" + $0.rawValue, "file-rejected-" + $0.rawValue] })
    public static var allNoticeIDs: Set<String> { Set(Notice.allCases.map(\.rawValue)).union(retiredNoticeIDs) }
}
