import Foundation

/// Combines instant local global airport catalog search with debounced online
/// Ctrip international flight POI autocomplete (plus Qunar fallback).
@MainActor
final class CitySearchService: ObservableObject {
    @Published var results: [CityOption] = []
    @Published var isSearchingOnline: Bool = false
    @Published var hasCompletedOnline: Bool = false
    @Published var onlineFailed: Bool = false

    private var currentQuery: String = ""
    private var searchTask: Task<Void, Never>?

    private static var responseCache: [String: [CityOption]] = [:]
    private static let maxCacheEntries = 200
    private static let hmtCodes: Set<String> = [
        "HKG", "MFM", "TPE", "KHH", "RMQ", "TSA", "TNN", "HUN", "MZG", "KNH"
    ]

    private static let browserUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 5.5
        cfg.timeoutIntervalForResource = 7.0
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    deinit {
        searchTask?.cancel()
    }

    func reset() {
        searchTask?.cancel()
        searchTask = nil
        currentQuery = ""
        results = []
        isSearchingOnline = false
        hasCompletedOnline = false
        onlineFailed = false
    }

    func updateQuery(_ rawQuery: String, limit: Int = 10, forceOnline: Bool = false) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        currentQuery = trimmed
        searchTask?.cancel()
        searchTask = nil

        guard !trimmed.isEmpty else {
            results = []
            isSearchingOnline = false
            hasCompletedOnline = false
            onlineFailed = false
            return
        }

        // 1. Instant local search (bundled 530+ global cities + custom_cities.json)
        let local = AirportCatalog.shared.search(trimmed, limit: limit)
        results = local
        onlineFailed = false

        let cacheKey = AirportCatalog.toSimplified(trimmed).lowercased()
        if !forceOnline, let cached = Self.responseCache[cacheKey] {
            results = Self.mergeResults(local: local, online: cached, query: trimmed, limit: limit)
            isSearchingOnline = false
            hasCompletedOnline = true
            return
        }

        guard shouldTriggerOnlineSearch(for: trimmed, localCount: local.count) else {
            isSearchingOnline = false
            hasCompletedOnline = false
            return
        }

        isSearchingOnline = true
        hasCompletedOnline = false

        let debounceNs: UInt64 = forceOnline ? 0 : (local.isEmpty ? 150_000_000 : 260_000_000)
        searchTask = Task { [weak self] in
            if debounceNs > 0 {
                try? await Task.sleep(nanoseconds: debounceNs)
            }
            guard !Task.isCancelled else { return }

            let (online, failed) = await Self.fetchOnlineSuggestions(query: trimmed, limit: limit)
            guard !Task.isCancelled else { return }
            guard let self, self.currentQuery == trimmed else { return }

            if !failed {
                if Self.responseCache.count >= Self.maxCacheEntries {
                    Self.responseCache.removeAll()
                }
                Self.responseCache[cacheKey] = online
            }

            let refreshedLocal = AirportCatalog.shared.search(trimmed, limit: limit)
            self.results = Self.mergeResults(local: refreshedLocal, online: online, query: trimmed, limit: limit)
            self.isSearchingOnline = false
            self.hasCompletedOnline = true
            self.onlineFailed = failed && self.results.isEmpty
        }
    }

    /// Directly resolves an arbitrary query (e.g. user pasted a city name and immediately pressed Add).
    func resolveDirectly(_ rawQuery: String) async -> CityOption? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let exact = AirportCatalog.shared.resolveExact(trimmed) {
            return exact
        }

        let cacheKey = AirportCatalog.toSimplified(trimmed).lowercased()
        if let cached = Self.responseCache[cacheKey], let first = cached.first {
            return first
        }

        let (online, failed) = await Self.fetchOnlineSuggestions(query: trimmed, limit: 6)
        if !failed {
            Self.responseCache[cacheKey] = online
        }

        let simpLow = AirportCatalog.toSimplified(trimmed).lowercased()
        let up = trimmed.uppercased()
        if let exactOnline = online.first(where: {
            $0.code == up
                || AirportCatalog.toSimplified($0.name).lowercased() == simpLow
                || $0.en.lowercased() == simpLow
        }) {
            return exactOnline
        }
        if online.count == 1 {
            return online[0]
        }
        if AirportCatalog.isValidIATACode(up) {
            if let first = online.first(where: { $0.code == up }) {
                return first
            }
            return CityOption(
                code: up,
                name: up,
                en: "",
                country: "",
                countryCode: "",
                airportSummary: "",
                matchedAirport: nil,
                domestic: false,
                hub: false,
                pinyin: "",
                shortPinyin: "",
                aliases: [],
                isOnline: true
            )
        }
        return online.first
    }

    private func shouldTriggerOnlineSearch(for query: String, localCount: Int) -> Bool {
        let hasNonASCII = query.unicodeScalars.contains { $0.value > 127 }
        if hasNonASCII {
            return query.count >= 1
        }
        return query.count >= 2 || localCount == 0
    }

    private static func mergeResults(
        local: [CityOption],
        online: [CityOption],
        query: String,
        limit: Int
    ) -> [CityOption] {
        guard !online.isEmpty else { return Array(local.prefix(limit)) }

        let qSimp = AirportCatalog.toSimplified(query)
        let qUp = qSimp.uppercased()
        let qLow = qSimp.lowercased()

        var merged: [CityOption] = []
        var seen = Set<String>()
        let localByCode = Dictionary(uniqueKeysWithValues: local.map { ($0.code, $0) })

        // First: if online has an exact city match that wasn't in local top hit (e.g. an obscure city), promote it
        var promotedOnline: [CityOption] = []
        var remainingOnline: [CityOption] = []
        for item in online {
            let isExactOnline = (item.code == qUp || item.name == qSimp || item.en.lowercased() == qLow)
            if isExactOnline && localByCode[item.code] == nil {
                promotedOnline.append(item)
            } else {
                remainingOnline.append(item)
            }
        }

        for item in promotedOnline {
            if seen.insert(item.code).inserted {
                merged.append(item)
            }
        }

        let onlineMatchedAp = Dictionary(
            online.compactMap { opt in opt.matchedAirport.map { (opt.code, $0) } },
            uniquingKeysWith: { first, _ in first }
        )

        for item in local {
            if seen.insert(item.code).inserted {
                if item.matchedAirport == nil, let hint = onlineMatchedAp[item.code] {
                    merged.append(item.withMatchedAirport(hint))
                } else {
                    merged.append(item)
                }
            }
        }

        for item in remainingOnline {
            if seen.insert(item.code).inserted {
                if let known = AirportCatalog.shared.cityOption(forCode: item.code) {
                    merged.append(item.matchedAirport != nil ? known.withMatchedAirport(item.matchedAirport) : known)
                } else {
                    merged.append(item)
                }
            }
        }

        return Array(merged.prefix(limit))
    }

    // MARK: - Network Providers (Ctrip POI Primary + Qunar Fallback)

    private static func fetchOnlineSuggestions(query: String, limit: Int) async -> ([CityOption], Bool) {
        let ctripResult = await fetchCtripPOI(query: query, limit: limit)
        switch ctripResult {
        case .success(let items) where !items.isEmpty:
            return (items, false)
        case .success:
            // Ctrip returned 0 items -> try Qunar fallback just in case
            if case .success(let fallback) = await fetchQunarSuggest(query: query, limit: limit), !fallback.isEmpty {
                return (fallback, false)
            }
            return ([], false)
        case .failure:
            // Ctrip network/CDN error -> fallback to Qunar
            switch await fetchQunarSuggest(query: query, limit: limit) {
            case .success(let fallback):
                return (fallback, false)
            case .failure:
                return ([], true)
            }
        }
    }

    private struct CtripPOIResponse: Decodable {
        let Data: [CtripPOINode]?
    }

    private struct CtripPOINode: Decodable {
        let Code: String?
        let Name: String?
        let EName: String?
        let CityName: String?
        let Country: String?
        let CountryCode: String?
        let Province: String?
        let Spell: String?
        let ShortSpell: String?
        let `Type`: Int?
        let Datas: [CtripPOINode]?
    }

    private static func fetchCtripPOI(query: String, limit: Int) async -> Result<[CityOption], Error> {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://flights.ctrip.com/international/search/api/poi/search?key=\(encoded)") else {
            return .success([])
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://flights.ctrip.com/", forHTTPHeaderField: "Referer")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                return .failure(URLError(.badServerResponse))
            }
            let decoded = try JSONDecoder().decode(CtripPOIResponse.self, from: data)
            let nodes = decoded.Data ?? []
            var out: [CityOption] = []
            var seen = Set<String>()

            func appendCity(_ node: CtripPOINode, matchedAirport: String? = nil) {
                guard out.count < limit else { return }
                let code = (node.Code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                guard AirportCatalog.isValidIATACode(code), !seen.contains(code) else { return }

                let rawCC = (node.CountryCode ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                let rawCountry = (node.Country ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let prov = (node.Province ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                let country: String
                let cc: String
                let domestic: Bool
                if code == "HKG" || prov == "香港" {
                    country = "中国香港"
                    cc = "HK"
                    domestic = false
                } else if code == "MFM" || prov == "澳门" {
                    country = "中国澳门"
                    cc = "MO"
                    domestic = false
                } else if hmtCodes.contains(code) || prov == "台湾" {
                    country = "中国台湾"
                    cc = "TW"
                    domestic = false
                } else {
                    country = rawCountry
                    cc = rawCC
                    domestic = (rawCC == "CN")
                }

                let rawName = (node.Name?.isEmpty == false ? node.Name! : (node.CityName ?? code))
                let cleanName = cleanCityName(rawName, code: code, country: country)
                let enName = (node.EName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let spell = (node.Spell ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let shortSpell = (node.ShortSpell ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

                var airportSummary = ""
                if let children = node.Datas {
                    for sub in children {
                        if sub.Type == 3,
                           let subCode = sub.Code,
                           AirportCatalog.isValidIATACode(subCode),
                           let subName = sub.Name, !subName.isEmpty {
                            airportSummary = subName
                            break
                        }
                    }
                }

                let alreadyLocal = AirportCatalog.shared.containsCity(code: code)
                seen.insert(code)
                out.append(
                    CityOption(
                        code: code,
                        name: cleanName,
                        en: enName,
                        country: country,
                        countryCode: cc,
                        airportSummary: airportSummary,
                        matchedAirport: matchedAirport,
                        domestic: domestic,
                        hub: false,
                        pinyin: spell,
                        shortPinyin: shortSpell,
                        aliases: [],
                        isOnline: !alreadyLocal
                    )
                )
            }

            for item in nodes {
                guard out.count < limit else { break }
                switch item.Type {
                case 5, 4:
                    appendCity(item)
                case 1:
                    // Country result -> expand its top cities
                    for child in (item.Datas ?? []) {
                        if child.Type == 5 || child.Type == 4 {
                            appendCity(child)
                        }
                    }
                case 3:
                    // Airport result -> resolve to parent city and attach airport hint
                    let apName = (item.Name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let apCode = (item.Code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    let apHint: String? = {
                        if !apName.isEmpty && AirportCatalog.isValidIATACode(apCode) {
                            return "\(apName) (\(apCode))"
                        }
                        return apName.isEmpty ? nil : apName
                    }()

                    var resolvedParent = false
                    for child in (item.Datas ?? []) {
                        if child.Type == 5 || child.Type == 4 {
                            appendCity(child, matchedAirport: apHint)
                            resolvedParent = true
                        }
                    }
                    if !resolvedParent && AirportCatalog.isValidIATACode(apCode) {
                        let fallbackNode = CtripPOINode(
                            Code: apCode,
                            Name: item.CityName ?? item.Name ?? apCode,
                            EName: item.EName,
                            CityName: item.CityName,
                            Country: item.Country,
                            CountryCode: item.CountryCode,
                            Province: item.Province,
                            Spell: item.Spell,
                            ShortSpell: item.ShortSpell,
                            Type: 5,
                            Datas: nil
                        )
                        appendCity(fallbackNode, matchedAirport: apHint)
                    }
                default:
                    // Ignore scenic spots (Type 0) and 4-letter region buckets (Type 7)
                    break
                }
            }
            return .success(out)
        } catch {
            return .failure(error)
        }
    }

    private struct QunarResponse: Decodable {
        let result: [QunarItem]?
    }

    private struct QunarItem: Decodable {
        let code: String?
        let key: String?
        let country: String?
        let airport: String?
    }

    private static func fetchQunarSuggest(query: String, limit: Int) async -> Result<[CityOption], Error> {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://www.qunar.com/suggest/livesearch2.jsp?q=\(encoded)") else {
            return .success([])
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://flight.qunar.com/", forHTTPHeaderField: "Referer")

        do {
            let (data, response) = try await session.data(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                return .failure(URLError(.badServerResponse))
            }
            let decoded = try JSONDecoder().decode(QunarResponse.self, from: data)
            var out: [CityOption] = []
            var seen = Set<String>()
            for item in (decoded.result ?? []) {
                guard out.count < limit else { break }
                let code = (item.code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                guard AirportCatalog.isValidIATACode(code), !seen.contains(code) else { continue }
                let country = (item.country ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let name = cleanCityName(item.key ?? code, code: code, country: country)
                let domestic = (country == "中国" && !hmtCodes.contains(code))
                let alreadyLocal = AirportCatalog.shared.containsCity(code: code)
                seen.insert(code)
                out.append(
                    CityOption(
                        code: code,
                        name: name,
                        en: "",
                        country: country,
                        countryCode: domestic ? "CN" : "",
                        airportSummary: (item.airport ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                        matchedAirport: nil,
                        domestic: domestic,
                        hub: false,
                        pinyin: "",
                        shortPinyin: "",
                        aliases: [],
                        isOnline: !alreadyLocal
                    )
                )
            }
            return .success(out)
        } catch {
            return .failure(error)
        }
    }

    private static func cleanCityName(_ rawName: String, code: String, country: String) -> String {
        if let local = AirportCatalog.shared.cityOption(forCode: code) {
            return local.name
        }
        var name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.hasPrefix("中国") && name.count >= 4 {
            name = String(name.dropFirst(2))
        }
        // Strip trailing country disambiguator like "伦敦(英国)" or "华盛顿(美国)" when country is shown separately
        if let openIdx = name.lastIndex(where: { $0 == "(" || $0 == "（" }),
           let closeIdx = name.lastIndex(where: { $0 == ")" || $0 == "）" }),
           openIdx < closeIdx {
            let inside = String(name[name.index(after: openIdx)..<closeIdx])
            let base = String(name[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !base.isEmpty && !country.isEmpty && (country.contains(inside) || inside.contains(country)) {
                name = base
            }
        }
        return name.isEmpty ? code : name
    }
}
