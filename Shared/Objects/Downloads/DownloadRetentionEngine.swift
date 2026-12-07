//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation

struct DownloadRetentionSettings: Equatable, Sendable {

    /// Default age-based retention in days (90 days by default; `nil` = never expire).
    var defaultRetentionDays: Int? = DownloadRetentionPreset.days90.rawValue
    /// When false, manually downloaded items are exempt from age-based expiration unless explicitly configured.
    var applyAgeExpiryToManualDownloads: Bool = false
    var watchedPurgePolicy: WatchedPurgePolicy = .never
    var maxStorageBytes: Int64?
    var minimumFreeSpaceBytes: Int64 = 1_073_741_824 // 1 GB
}

enum PurgeReason: Equatable, Sendable {

    case expiredAge(days: Int)
    case watched
    case storageQuota
    case lowDiskSpace
    case orphanedContainer
}

struct PurgeDecision: Equatable, Sendable {

    let recordID: String
    let reason: PurgeReason
    let reclaimedBytes: Int64
}

/// Pure, deterministic retention & storage cleanup engine.
/// Evaluates 90-day (configurable) age expiry, watched-item purging, storage quotas,
/// low-disk-space protection, pin exemptions, and orphaned parent container cleanup.
enum DownloadRetentionEngine {

    static func evaluatePurgeCandidates(
        records: [DownloadRecord],
        rules: [AutoDownloadRule],
        settings: DownloadRetentionSettings,
        availableDiskBytes: Int64,
        now: Date = .now
    ) -> [PurgeDecision] {
        let rulesByID = Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) })
        let completedMedia = records.filter(\.isCompletedMedia)

        var decisions = expiredAgeDecisions(
            in: completedMedia,
            rulesByID: rulesByID,
            settings: settings,
            now: now
        )
        var purgedIDs = Set(decisions.map(\.recordID))

        let watched = watchedPurgeDecisions(
            in: completedMedia,
            excluding: purgedIDs,
            rulesByID: rulesByID,
            settings: settings,
            now: now
        )
        decisions.append(contentsOf: watched)
        purgedIDs.formUnion(watched.map(\.recordID))

        let reclaimedSoFar = decisions.reduce(Int64(0)) { $0 + $1.reclaimedBytes }
        let evicted = storageEvictionDecisions(
            in: completedMedia.filter { !purgedIDs.contains($0.id) },
            settings: settings,
            projectedAvailableBytes: availableDiskBytes + reclaimedSoFar
        )
        decisions.append(contentsOf: evicted)
        purgedIDs.formUnion(evicted.map(\.recordID))

        decisions.append(contentsOf: orphanedContainerDecisions(in: records, purgedIDs: purgedIDs))
        return decisions
    }

    private static func expiredAgeDecisions(
        in completedMedia: [DownloadRecord],
        rulesByID: [UUID: AutoDownloadRule],
        settings: DownloadRetentionSettings,
        now: Date
    ) -> [PurgeDecision] {
        completedMedia.compactMap { record in
            guard !record.isPinned else { return nil }

            let rule = record.origin.ruleID.flatMap { rulesByID[$0] }
            guard let expiry = record.expirationDate(
                ruleRetentionDays: rule?.retentionDays,
                globalDefaultDays: settings.defaultRetentionDays,
                applyToManualDownloads: settings.applyAgeExpiryToManualDownloads
            ), now >= expiry else {
                return nil
            }

            let effectiveDays = record.customRetentionDays
                ?? rule?.retentionDays
                ?? settings.defaultRetentionDays
                ?? 0
            return PurgeDecision(
                recordID: record.id,
                reason: .expiredAge(days: effectiveDays),
                reclaimedBytes: record.actualFileSize
            )
        }
    }

    private static func watchedPurgeDecisions(
        in completedMedia: [DownloadRecord],
        excluding purgedIDs: Set<String>,
        rulesByID: [UUID: AutoDownloadRule],
        settings: DownloadRetentionSettings,
        now: Date
    ) -> [PurgeDecision] {
        completedMedia.compactMap { record in
            guard !record.isPinned, !purgedIDs.contains(record.id) else { return nil }

            let rule = record.origin.ruleID.flatMap { rulesByID[$0] }
            let policy = rule?.watchedPurgeOverride ?? settings.watchedPurgePolicy
            guard let graceInterval = policy.graceInterval,
                  let watchedAt = record.watchedAt,
                  record.item.userData?.isPlayed == true,
                  now.timeIntervalSince(watchedAt) >= graceInterval
            else {
                return nil
            }

            return PurgeDecision(
                recordID: record.id,
                reason: .watched,
                reclaimedBytes: record.actualFileSize
            )
        }
    }

    private static func storageEvictionDecisions(
        in remainingMedia: [DownloadRecord],
        settings: DownloadRetentionSettings,
        projectedAvailableBytes: Int64
    ) -> [PurgeDecision] {
        var currentTotalBytes = remainingMedia.reduce(Int64(0)) { $0 + $1.actualFileSize }
        var available = projectedAvailableBytes
        let evictable = remainingMedia
            .filter { !$0.isPinned }
            .sorted(by: isEvictedEarlier)

        var decisions: [PurgeDecision] = []
        for record in evictable {
            let overQuota = settings.maxStorageBytes.map { currentTotalBytes > $0 } ?? false
            let lowDisk = available < settings.minimumFreeSpaceBytes
            guard overQuota || lowDisk else { break }

            decisions.append(
                PurgeDecision(
                    recordID: record.id,
                    reason: overQuota ? .storageQuota : .lowDiskSpace,
                    reclaimedBytes: record.actualFileSize
                )
            )
            currentTotalBytes = max(0, currentTotalBytes - record.actualFileSize)
            available += record.actualFileSize
        }
        return decisions
    }

    private static func isEvictedEarlier(_ lhs: DownloadRecord, _ rhs: DownloadRecord) -> Bool {
        if lhs.origin.isAutoRule != rhs.origin.isAutoRule {
            return lhs.origin.isAutoRule
        }
        let lhsDate = lhs.lastPlayedAt ?? lhs.completedAt ?? lhs.createdAt
        let rhsDate = rhs.lastPlayedAt ?? rhs.completedAt ?? rhs.createdAt
        return lhsDate < rhsDate
    }

    private static func orphanedContainerDecisions(
        in records: [DownloadRecord],
        purgedIDs: Set<String>
    ) -> [PurgeDecision] {
        var referenced = Set<String>()
        for media in records where media.isMedia && !purgedIDs.contains(media.id) {
            referenced.formUnion(parentLinks(of: media))
        }

        let containersByID = Dictionary(uniqueKeysWithValues: records.filter { !$0.isMedia }.map { ($0.id, $0) })
        var frontier = Array(referenced)
        while let id = frontier.popLast() {
            guard let container = containersByID[id] else { continue }

            for parentID in parentLinks(of: container) where referenced.insert(parentID).inserted {
                frontier.append(parentID)
            }
        }

        return records.compactMap { record in
            guard !record.isMedia, !referenced.contains(record.id) else { return nil }

            return PurgeDecision(
                recordID: record.id,
                reason: .orphanedContainer,
                reclaimedBytes: record.actualFileSize
            )
        }
    }

    private static func parentLinks(of record: DownloadRecord) -> [String] {
        var links = record.parentIDs
        if let seriesID = record.item.seriesID {
            links.append(seriesID)
        }
        if let seasonID = record.item.seasonID {
            links.append(seasonID)
        }
        return links
    }
}
