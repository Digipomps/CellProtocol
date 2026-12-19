// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  SkeletonVideo.swift
//  CellBase
//
//  skeleton-spec/1.3-utkast, avsnitt 15: Video. Elementet sier bare hva som skal
//  vises. Kontroller vises alltid, avspillingen starter aldri av seg selv, og bare
//  absolutte http/https-adresser godtas (`SkeletonMediaSource`).
//

import Foundation

public struct SkeletonVideo: Codable, Identifiable {
    public var id = UUID()
    public var url: String?
    public var urlKeypath: String?
    public var posterURL: String?
    public var posterKeypath: String?
    public var captionsURL: String?
    public var captionsKeypath: String?
    public var captionsLanguage: String?
    public var alt: String?
    public var altKeypath: String?
    public var title: String?
    public var modifiers: SkeletonModifiers?

    public init(
        id: UUID = UUID(),
        url: String? = nil,
        urlKeypath: String? = nil,
        posterURL: String? = nil,
        posterKeypath: String? = nil,
        captionsURL: String? = nil,
        captionsKeypath: String? = nil,
        captionsLanguage: String? = nil,
        alt: String? = nil,
        altKeypath: String? = nil,
        title: String? = nil,
        modifiers: SkeletonModifiers? = nil
    ) {
        self.id = id
        self.url = url
        self.urlKeypath = urlKeypath
        self.posterURL = posterURL
        self.posterKeypath = posterKeypath
        self.captionsURL = captionsURL
        self.captionsKeypath = captionsKeypath
        self.captionsLanguage = captionsLanguage
        self.alt = alt
        self.altKeypath = altKeypath
        self.title = title
        self.modifiers = modifiers
    }

    enum ElementKey: CodingKey { case Video }
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, url, urlKeypath, posterURL, posterKeypath, captionsURL, captionsKeypath, captionsLanguage
        case alt, altKeypath, title, modifiers
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // 1.4: et `id` som ikke er en gyldig UUID ignoreres.
        if let rawID = try? container.decodeIfPresent(String.self, forKey: .id), let decodedID = UUID(uuidString: rawID) {
            self.id = decodedID
        }
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.urlKeypath = try container.decodeIfPresent(String.self, forKey: .urlKeypath)
        self.posterURL = try container.decodeIfPresent(String.self, forKey: .posterURL)
        self.posterKeypath = try container.decodeIfPresent(String.self, forKey: .posterKeypath)
        self.captionsURL = try container.decodeIfPresent(String.self, forKey: .captionsURL)
        self.captionsKeypath = try container.decodeIfPresent(String.self, forKey: .captionsKeypath)
        self.captionsLanguage = try container.decodeIfPresent(String.self, forKey: .captionsLanguage)
        self.alt = try container.decodeIfPresent(String.self, forKey: .alt)
        self.altKeypath = try container.decodeIfPresent(String.self, forKey: .altKeypath)
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.modifiers = try container.decodeIfPresent(SkeletonModifiers.self, forKey: .modifiers)
        if SkeletonDataBinding.normalized(url) == nil && SkeletonDataBinding.normalized(urlKeypath) == nil {
            throw SkeletonFormatError(field: "url", reason: "Video requires url or urlKeypath")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: ElementKey.self)
        var element = container.nestedContainer(keyedBy: CodingKeys.self, forKey: .Video)
        try element.encode(id.uuidString, forKey: .id)
        try element.encodeIfPresent(url, forKey: .url)
        try element.encodeIfPresent(urlKeypath, forKey: .urlKeypath)
        try element.encodeIfPresent(posterURL, forKey: .posterURL)
        try element.encodeIfPresent(posterKeypath, forKey: .posterKeypath)
        try element.encodeIfPresent(captionsURL, forKey: .captionsURL)
        try element.encodeIfPresent(captionsKeypath, forKey: .captionsKeypath)
        try element.encodeIfPresent(captionsLanguage, forKey: .captionsLanguage)
        try element.encodeIfPresent(alt, forKey: .alt)
        try element.encodeIfPresent(altKeypath, forKey: .altKeypath)
        try element.encodeIfPresent(title, forKey: .title)
        try element.encodeIfPresent(modifiers, forKey: .modifiers)
    }

    /// 15.2: den virksomme adressen. `read` gir verdien for en keypath, eller nil når
    /// verdien ikke er lastet (manglende nøkkel eller lesefeil, 2.4a).
    public func source(read: (String) -> ValueType?) -> SkeletonMediaSource {
        SkeletonMediaSource.resolve(literal: url, keypath: urlKeypath, read: read)
    }

    public func poster(read: (String) -> ValueType?) -> SkeletonMediaSource {
        SkeletonMediaSource.resolve(literal: posterURL, keypath: posterKeypath, read: read)
    }

    public func captions(read: (String) -> ValueType?) -> SkeletonMediaSource {
        SkeletonMediaSource.resolve(literal: captionsURL, keypath: captionsKeypath, read: read)
    }
}

/// 15.2: `notLoaded`, `ready(url)` eller `invalid(reason)`.
public enum SkeletonMediaSource: Equatable {
    case notLoaded
    case ready(String)
    case invalid(String)

    public var state: String {
        switch self {
        case .notLoaded: return "notLoaded"
        case .ready: return "ready"
        case .invalid: return "invalid"
        }
    }

    /// 15.2 trinn 3: en absolutt http/https-adresse.
    public static func check(_ raw: String) -> SkeletonMediaSource {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = SkeletonMarkdown.scheme(of: trimmed) else { return .invalid("invalidURL") }
        guard scheme == "http" || scheme == "https" else { return .invalid("unsupportedScheme") }
        guard let components = URLComponents(string: trimmed), let host = components.host, host.isEmpty == false else {
            return .invalid("invalidURL")
        }
        return .ready(trimmed)
    }

    public static func resolve(literal: String?, keypath: String?, read: (String) -> ValueType?) -> SkeletonMediaSource {
        if let keypath = SkeletonDataBinding.normalized(keypath) {
            guard let value = read(keypath) else { return .notLoaded }
            guard case .string(let string) = value else { return .invalid("invalidURL") }
            return check(string)
        }
        if let literal { return check(literal) }
        return .notLoaded
    }
}
