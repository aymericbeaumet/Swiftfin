//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import Foundation
import JellyfinAPI

enum DownloadSortOption: String, CaseIterable, Displayable, Hashable, Identifiable, Sendable {

    case dateAdded
    case name
    case size
    case expiringSoon

    var id: String {
        rawValue
    }

    var displayTitle: String {
        switch self {
        case .dateAdded:
            L10n.downloadSortDateAdded
        case .name:
            L10n.name
        case .size:
            L10n.size
        case .expiringSoon:
            L10n.downloadSortExpiringSoon
        }
    }
}

extension [BaseItemDto] {

    /// Pure local filtering and sorting mirroring Jellyfin's server-side `ItemFilterCollection`.
    func locallyFiltered(using filters: ItemFilterCollection) -> [BaseItemDto] {
        let allowedTypes = Set(filters.itemTypes)
        let loweredQuery = filters.query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let genres = Set(filters.genres.map { $0.value.lowercased() })
        let ratings = Set(filters.officialRatings.map { $0.value.lowercased() })
        let tags = Set(filters.tags.map { $0.value.lowercased() })
        let years = Set(filters.years.compactMap { Int($0.value) })
        let letters = Set(filters.letter.map(\.value))

        return filter { item in
            Self.matches(item, allowedTypes: allowedTypes, query: loweredQuery) &&
                Self.matchesMetadata(item, genres: genres, ratings: ratings, tags: tags, years: years) &&
                Self.matchesLetter(item, letters: letters) &&
                Self.matchesTraits(item, traits: filters.traits)
        }
        .locallySorted(by: filters.sortBy.first, order: filters.sortOrder.first)
    }

    private static func matches(
        _ item: BaseItemDto,
        allowedTypes: Set<BaseItemKind>,
        query: String
    ) -> Bool {
        if !allowedTypes.isEmpty, item.type.map({ allowedTypes.contains($0) }) != true {
            return false
        }
        guard !query.isEmpty else { return true }

        let haystacks = [item.name, item.originalTitle, item.seriesName, item.seasonName, item.overview]
        return haystacks.contains { $0?.lowercased().contains(query) == true }
    }

    private static func matchesMetadata(
        _ item: BaseItemDto,
        genres: Set<String>,
        ratings: Set<String>,
        tags: Set<String>,
        years: Set<Int>
    ) -> Bool {
        if !genres.isEmpty, genres.isDisjoint(with: (item.genres ?? []).map { $0.lowercased() }) {
            return false
        }
        if !ratings.isEmpty, item.officialRating.map({ ratings.contains($0.lowercased()) }) != true {
            return false
        }
        if !tags.isEmpty, tags.isDisjoint(with: (item.tags ?? []).map { $0.lowercased() }) {
            return false
        }
        if !years.isEmpty, item.productionYear.map({ years.contains($0) }) != true {
            return false
        }
        return true
    }

    private static func matchesLetter(_ item: BaseItemDto, letters: Set<String>) -> Bool {
        guard !letters.isEmpty else { return true }
        guard let first = (item.sortName ?? item.name)?.trimmingCharacters(in: .whitespaces).first else {
            return false
        }

        return letters.contains(String(first).uppercased()) || (letters.contains("#") && !first.isLetter)
    }

    private static func matchesTraits(_ item: BaseItemDto, traits: [ItemTrait]) -> Bool {
        traits.allSatisfy { trait in
            switch trait {
            case .isPlayed:
                item.userData?.isPlayed == true
            case .isUnplayed:
                item.userData?.isPlayed != true
            case .isFavorite:
                item.userData?.isFavorite == true
            default:
                true
            }
        }
    }

    private func locallySorted(by sortBy: ItemSortBy?, order: ItemSortOrder?) -> [BaseItemDto] {
        let ascending = (order ?? .ascending) == .ascending

        if sortBy == .random {
            return shuffled()
        }

        return sorted { lhs, rhs in
            let comparison: ComparisonResult = switch sortBy {
            case .dateCreated:
                compareOptional(lhs.dateCreated, rhs.dateCreated)
            case .premiereDate:
                compareOptional(lhs.premiereDate, rhs.premiereDate)
            case .communityRating:
                compareOptional(lhs.communityRating, rhs.communityRating)
            case .criticRating:
                compareOptional(lhs.criticRating, rhs.criticRating)
            case .runtime:
                compareOptional(lhs.runTimeTicks, rhs.runTimeTicks)
            case .datePlayed:
                compareOptional(lhs.userData?.lastPlayedDate, rhs.userData?.lastPlayedDate)
            default:
                (lhs.sortName ?? lhs.name ?? "").localizedCaseInsensitiveCompare(rhs.sortName ?? rhs.name ?? "")
            }

            if comparison == .orderedSame {
                return (lhs.id ?? "") < (rhs.id ?? "")
            }

            return ascending ? comparison == .orderedAscending : comparison == .orderedDescending
        }
    }
}

private func compareOptional<T: Comparable>(_ lhs: T?, _ rhs: T?) -> ComparisonResult {
    switch (lhs, rhs) {
    case let (l?, r?):
        if l < r {
            return .orderedAscending
        }
        if l > r {
            return .orderedDescending
        }
        return .orderedSame

    case (nil, nil):
        return .orderedSame

    case (nil, _?):
        return .orderedAscending

    case (_?, nil):
        return .orderedDescending
    }
}
