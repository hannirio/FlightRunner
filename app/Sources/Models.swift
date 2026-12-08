import Foundation

// MARK: - Airport & City Catalog (bundled airports.json + dynamic ~/.flight-widget/custom_cities.json)

struct AirportRecord: Codable {
    let code: String
    let cityCode: String
    let name: String
    let en: String
    let airport: String
    let lat: Double
    let lon: Double
    let domestic: Bool
    let hub: Bool
    let country: String?
    let countryCode: String?
    let pinyin: String?
    let shortPinyin: String?
    let aliases: [String]?

    enum CodingKeys: String, CodingKey {
        case code
        case cityCode = "city_code"
        case name, en, airport, lat, lon, domestic, hub, country
        case countryCode = "country_code"
        case pinyin
        case shortPinyin = "short_pinyin"
        case aliases
    }

    init(
        code: String,
        cityCode: String,
        name: String,
        en: String,
        airport: String,
        lat: Double = 0.0,
        lon: Double = 0.0,
        domestic: Bool = false,
        hub: Bool = false,
        country: String? = nil,
        countryCode: String? = nil,
        pinyin: String? = nil,
        shortPinyin: String? = nil,
        aliases: [String]? = nil
    ) {
        self.code = code
        self.cityCode = cityCode
        self.name = name
        self.en = en
        self.airport = airport
        self.lat = lat
        self.lon = lon
        self.domestic = domestic
        self.hub = hub
        self.country = country
        self.countryCode = countryCode
        self.pinyin = pinyin
        self.shortPinyin = shortPinyin
        self.aliases = aliases
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.code = try c.decode(String.self, forKey: .code)
        self.cityCode = try c.decodeIfPresent(String.self, forKey: .cityCode) ?? self.code
        self.name = try c.decode(String.self, forKey: .name)
        self.en = try c.decodeIfPresent(String.self, forKey: .en) ?? ""
        self.airport = try c.decodeIfPresent(String.self, forKey: .airport) ?? ""
        self.lat = try c.decodeIfPresent(Double.self, forKey: .lat) ?? 0.0
        self.lon = try c.decodeIfPresent(Double.self, forKey: .lon) ?? 0.0
        self.domestic = try c.decodeIfPresent(Bool.self, forKey: .domestic) ?? false
        self.hub = try c.decodeIfPresent(Bool.self, forKey: .hub) ?? false
        self.country = try c.decodeIfPresent(String.self, forKey: .country)
        self.countryCode = try c.decodeIfPresent(String.self, forKey: .countryCode)
        self.pinyin = try c.decodeIfPresent(String.self, forKey: .pinyin)
        self.shortPinyin = try c.decodeIfPresent(String.self, forKey: .shortPinyin)
        self.aliases = try c.decodeIfPresent([String].self, forKey: .aliases)
    }
}

struct CityOption: Identifiable, Hashable {
    let code: String
    let name: String
    let en: String
    let country: String
    let countryCode: String
    let airportSummary: String
    let matchedAirport: String?
    let domestic: Bool
    let hub: Bool
    let pinyin: String
    let shortPinyin: String
    let aliases: [String]
    let isOnline: Bool

    var id: String { code }

    var subtitleText: String {
        var parts: [String] = []
        if !en.isEmpty {
            parts.append(en)
        }
        if !country.isEmpty && country != name {
            parts.append(country)
        }
        return parts.joined(separator: " · ")
    }

    func withMatchedAirport(_ airportHint: String?) -> CityOption {
        CityOption(
            code: code,
            name: name,
            en: en,
            country: country,
            countryCode: countryCode,
            airportSummary: airportSummary,
            matchedAirport: airportHint,
            domestic: domestic,
            hub: hub,
            pinyin: pinyin,
            shortPinyin: shortPinyin,
            aliases: aliases,
            isOnline: isOnline
        )
    }
}

final class AirportCatalog {
    static let shared = AirportCatalog()

    private let lock = NSLock()
    private let customCitiesURL: URL
    private(set) var airports: [AirportRecord] = []
    private(set) var cities: [CityOption] = []
    private var byCode: [String: AirportRecord] = [:]
    private var byName: [String: AirportRecord] = [:]
    private var byAlias: [String: AirportRecord] = [:]
    private var byPinyin: [String: AirportRecord] = [:]
    private var cityByCode: [String: CityOption] = [:]
    private var airportsByCityCode: [String: [AirportRecord]] = [:]

    private init() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        let dataDir: URL
        if let customHome = [env["FLIGHT_RUNNER_HOME"], env["FLIGHT_WIDGET_HOME"]]
            .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty }) {
            dataDir = URL(fileURLWithPath: (customHome as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            dataDir = home.appendingPathComponent(".flight-widget", isDirectory: true)
        }
        self.customCitiesURL = dataDir.appendingPathComponent("custom_cities.json")

        var loaded: [AirportRecord] = []
        var candidates: [URL] = []
        if let resURL = Bundle.main.url(forResource: "airports", withExtension: "json") {
            candidates.append(resURL)
        }
        if let plistDir = (Bundle.main.object(forInfoDictionaryKey: "FlightRunnerProjectDir") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "FlightWidgetProjectDir") as? String),
           !plistDir.isEmpty, plistDir != "__PROJECT_DIR__" {
            candidates.append(URL(fileURLWithPath: plistDir).appendingPathComponent("engine/airports.json"))
        }
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
        candidates.append(cwd.appendingPathComponent("engine/airports.json"))
        candidates.append(cwd.deletingLastPathComponent().appendingPathComponent("engine/airports.json"))
        candidates.append(Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("engine/airports.json"))
        candidates.append(dataDir.appendingPathComponent("runtime/engine/airports.json"))
        candidates.append(home.appendingPathComponent("Desktop/FlightRunner/engine/airports.json"))
        candidates.append(home.appendingPathComponent("Desktop/flight-widget/engine/airports.json"))

        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([AirportRecord].self, from: data),
               !decoded.isEmpty {
                loaded = decoded
                break
            }
        }

        // Merge any user-cached online cities from ~/.flight-widget/custom_cities.json
        var seenCodes = Set(loaded.map { $0.code.uppercased() })
        if let customData = try? Data(contentsOf: customCitiesURL),
           let customRecords = try? JSONDecoder().decode([AirportRecord].self, from: customData) {
            for rec in customRecords {
                let up = rec.code.uppercased()
                if Self.isValidIATACode(up), !seenCodes.contains(up) {
                    seenCodes.insert(up)
                    loaded.append(rec)
                }
            }
        }

        rebuildIndexesLocked(from: loaded)
    }

    private func rebuildIndexesLocked(from records: [AirportRecord]) {
        self.airports = records

        var codeMap: [String: AirportRecord] = [:]
        var nameMap: [String: AirportRecord] = [:]
        var aliasMap: [String: AirportRecord] = [:]
        var pinyinMap: [String: AirportRecord] = [:]
        var cityMap: [String: CityOption] = [:]
        var cityAliases: [String: [String]] = [:]
        var cityAirports: [String: [AirportRecord]] = [:]
        var cityOrder: [String] = []

        for a in records {
            let upCode = a.code.uppercased()
            let cCode = a.cityCode.uppercased()
            codeMap[upCode] = a
            if codeMap[cCode] == nil || upCode == cCode {
                codeMap[cCode] = a
            }
            if nameMap[a.name] == nil || upCode == cCode {
                nameMap[a.name] = a
            }
            let py = (a.pinyin ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !py.isEmpty && (pinyinMap[py] == nil || upCode == cCode) {
                pinyinMap[py] = a
            }
            for al in (a.aliases ?? []) {
                let key = Self.toSimplified(al).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !key.isEmpty && (aliasMap[key] == nil || upCode == cCode) {
                    aliasMap[key] = a
                }
                if !al.isEmpty {
                    var list = cityAliases[cCode] ?? []
                    if !list.contains(al) {
                        list.append(al)
                        cityAliases[cCode] = list
                    }
                }
            }

            cityAirports[cCode, default: []].append(a)

            let effectiveCountry: String = {
                if let co = a.country, !co.isEmpty { return co }
                return a.domestic ? "中国" : ""
            }()
            let effectiveCC: String = {
                if let cc = a.countryCode, !cc.isEmpty { return cc.uppercased() }
                return a.domestic ? "CN" : ""
            }()
            let effectiveShortPy = (a.shortPinyin ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            if cityMap[cCode] == nil {
                cityOrder.append(cCode)
                cityMap[cCode] = CityOption(
                    code: cCode,
                    name: a.name,
                    en: a.en,
                    country: effectiveCountry,
                    countryCode: effectiveCC,
                    airportSummary: a.airport,
                    matchedAirport: nil,
                    domestic: a.domestic,
                    hub: a.hub,
                    pinyin: py,
                    shortPinyin: effectiveShortPy,
                    aliases: cityAliases[cCode] ?? [],
                    isOnline: false
                )
            } else if upCode == cCode {
                let prev = cityMap[cCode]
                let summary = (!a.airport.isEmpty && a.airport != a.name) ? a.airport : (prev?.airportSummary ?? a.airport)
                cityMap[cCode] = CityOption(
                    code: cCode,
                    name: a.name,
                    en: a.en,
                    country: effectiveCountry.isEmpty ? (prev?.country ?? "") : effectiveCountry,
                    countryCode: effectiveCC.isEmpty ? (prev?.countryCode ?? "") : effectiveCC,
                    airportSummary: summary,
                    matchedAirport: nil,
                    domestic: a.domestic,
                    hub: a.hub || (prev?.hub ?? false),
                    pinyin: py.isEmpty ? (prev?.pinyin ?? "") : py,
                    shortPinyin: effectiveShortPy.isEmpty ? (prev?.shortPinyin ?? "") : effectiveShortPy,
                    aliases: cityAliases[cCode] ?? (prev?.aliases ?? []),
                    isOnline: false
                )
            } else if let prev = cityMap[cCode] {
                let summary: String
                if prev.airportSummary.isEmpty || prev.airportSummary == prev.name {
                    summary = a.airport
                } else {
                    summary = prev.airportSummary
                }
                cityMap[cCode] = CityOption(
                    code: prev.code,
                    name: prev.name,
                    en: prev.en,
                    country: prev.country.isEmpty ? effectiveCountry : prev.country,
                    countryCode: prev.countryCode.isEmpty ? effectiveCC : prev.countryCode,
                    airportSummary: summary,
                    matchedAirport: nil,
                    domestic: prev.domestic,
                    hub: prev.hub || a.hub,
                    pinyin: prev.pinyin.isEmpty ? py : prev.pinyin,
                    shortPinyin: prev.shortPinyin.isEmpty ? effectiveShortPy : prev.shortPinyin,
                    aliases: cityAliases[cCode] ?? prev.aliases,
                    isOnline: false
                )
            }
        }

        self.byCode = codeMap
        self.byName = nameMap
        self.byAlias = aliasMap
        self.byPinyin = pinyinMap
        self.cityByCode = cityMap
        self.airportsByCityCode = cityAirports
        self.cities = cityOrder.compactMap { cityMap[$0] }
    }

    static func isValidIATACode(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard s.count == 3 else { return false }
        return s.unicodeScalars.allSatisfy { $0.value >= 65 && $0.value <= 90 }
    }

    static func toSimplified(_ raw: String) -> String {
        guard raw.unicodeScalars.contains(where: { $0.value > 127 }) else { return raw }
        return raw.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? raw
    }

    static func compactASCII(_ raw: String) -> String {
        raw.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    func containsCity(code: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return byCode[code.uppercased()] != nil
    }

    func cityOption(forCode code: String) -> CityOption? {
        lock.lock()
        defer { lock.unlock() }
        let up = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let direct = cityByCode[up] {
            return direct
        }
        if let ap = byCode[up], let parent = cityByCode[ap.cityCode.uppercased()] {
            return parent
        }
        return nil
    }

    /// Persist an online-resolved city into memory and ~/.flight-widget/custom_cities.json so
    /// both Swift UI (CardView/SettingsView) and Python monitor.py recognize its Chinese name & metadata.
    func registerOnlineCity(_ option: CityOption) {
        let up = option.code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard Self.isValidIATACode(up) else { return }

        let newRec = AirportRecord(
            code: up,
            cityCode: up,
            name: option.name.isEmpty ? up : option.name,
            en: option.en,
            airport: option.airportSummary,
            lat: 0.0,
            lon: 0.0,
            domestic: option.domestic,
            hub: option.hub,
            country: option.country.isEmpty ? nil : option.country,
            countryCode: option.countryCode.isEmpty ? nil : option.countryCode.uppercased(),
            pinyin: option.pinyin.isEmpty ? nil : option.pinyin.lowercased(),
            shortPinyin: option.shortPinyin.isEmpty ? nil : option.shortPinyin.lowercased(),
            aliases: option.aliases.isEmpty ? nil : option.aliases
        )

        var shouldPersist = false
        lock.lock()
        if byCode[up] == nil {
            var updated = airports
            updated.append(newRec)
            rebuildIndexesLocked(from: updated)
            shouldPersist = true
        }
        lock.unlock()

        guard shouldPersist else { return }
        let url = customCitiesURL
        DispatchQueue.global(qos: .utility).async {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var stored: [AirportRecord] = []
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode([AirportRecord].self, from: data) {
                stored = decoded
            }
            if !stored.contains(where: { $0.code.uppercased() == up }) {
                stored.append(newRec)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted]
                if let encoded = try? encoder.encode(stored) {
                    try? encoded.write(to: url, options: .atomic)
                }
            }
        }
    }

    /// Strict resolution: only returns a CityOption if the input unambiguously identifies a city in the catalog.
    func resolveExact(_ rawInput: String) -> CityOption? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let simp = Self.toSimplified(trimmed)
        let up = simp.uppercased()
        let low = simp.lowercased()
        let compact = Self.compactASCII(simp)

        lock.lock()
        defer { lock.unlock() }

        if let a = byCode[up], let city = cityByCode[a.cityCode.uppercased()] {
            return city
        }
        if let a = byName[simp], let city = cityByCode[a.cityCode.uppercased()] {
            return city
        }
        if let a = byAlias[low], let city = cityByCode[a.cityCode.uppercased()] {
            return city
        }
        if let a = airports.first(where: { $0.en.lowercased() == low }),
           let city = cityByCode[a.cityCode.uppercased()] {
            return city
        }
        if !compact.isEmpty, let a = byPinyin[compact], let city = cityByCode[a.cityCode.uppercased()] {
            return city
        }
        return nil
    }

    func normalize(_ rawInput: String) -> (code: String, name: String) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("SZX", "深圳") }
        if let exact = resolveExact(trimmed) {
            return (exact.code, exact.name)
        }
        return (trimmed.uppercased(), trimmed)
    }

    func displayName(for codeOrName: String, fallbackName: String? = nil) -> String {
        if let exact = resolveExact(codeOrName) {
            return exact.name
        }
        if let fb = fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
            return fb
        }
        return normalize(codeOrName).name
    }

    func shortTag(for cityName: String) -> String {
        let map: [String: String] = [
            "深圳": "深", "香港": "港", "广州": "广", "澳门": "澳", "珠海": "珠",
            "上海": "沪", "北京": "京", "杭州": "杭", "成都": "蓉", "重庆": "渝",
            "南京": "宁", "武汉": "汉", "长沙": "湘", "厦门": "厦", "西安": "陕",
            "台北": "台", "东京": "东", "大阪": "阪", "首尔": "首"
        ]
        if let s = map[cityName] { return s }
        return String(cityName.prefix(2))
    }

    func search(_ query: String, limit: Int = 10) -> [CityOption] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let q = Self.toSimplified(trimmed)
        let up = q.uppercased()
        let low = q.lowercased()
        let compact = Self.compactASCII(q)
        let isPureASCII = q.unicodeScalars.allSatisfy { $0.value < 128 }

        lock.lock()
        let currentCities = cities
        let currentAirportsByCity = airportsByCityCode
        lock.unlock()

        var scored: [(score: Int, hubRank: Int, order: Int, option: CityOption)] = []
        scored.reserveCapacity(32)

        for (idx, c) in currentCities.enumerated() {
            let enLow = c.en.lowercased()
            let enCompact = Self.compactASCII(c.en)
            let countryLow = c.country.lowercased()
            let aliasLows = c.aliases.map { Self.toSimplified($0).lowercased() }

            var bestScore: Int? = nil
            var matchedApHint: String? = nil

            // Check specific airports under this city (e.g. KIX -> OSA, PVG -> SHA, NRT -> TYO)
            let aps = currentAirportsByCity[c.code] ?? []
            var exactApCodeMatch: AirportRecord? = nil
            var prefixApMatch: AirportRecord? = nil
            var containsApMatch: AirportRecord? = nil
            for ap in aps {
                let apCode = ap.code.uppercased()
                let apNameLow = Self.toSimplified(ap.airport).lowercased()
                if apCode == up && apCode != c.code {
                    exactApCodeMatch = ap
                    break
                } else if apCode.hasPrefix(up) && apCode != c.code && prefixApMatch == nil {
                    prefixApMatch = ap
                } else if !apNameLow.isEmpty && apNameLow.contains(low) && containsApMatch == nil {
                    containsApMatch = ap
                }
            }

            if c.code == up {
                bestScore = 0
            } else if c.name == q || aliasLows.contains(low) {
                bestScore = 1
            } else if let ap = exactApCodeMatch {
                bestScore = 2
                matchedApHint = "\(ap.airport) (\(ap.code))"
            } else if enLow == low || (!compact.isEmpty && (c.pinyin == compact || enCompact == compact)) {
                bestScore = 3
            } else if !compact.isEmpty && isPureASCII && c.shortPinyin == compact {
                bestScore = 4
            } else if c.code.hasPrefix(up)
                || c.name.hasPrefix(q)
                || aliasLows.contains(where: { $0.hasPrefix(low) })
                || enLow.hasPrefix(low)
                || (!compact.isEmpty && (c.pinyin.hasPrefix(compact) || enCompact.hasPrefix(compact))) {
                bestScore = 5
            } else if !compact.isEmpty && isPureASCII && compact.count >= 2 && c.shortPinyin.hasPrefix(compact) {
                bestScore = 6
            } else if let ap = prefixApMatch {
                bestScore = 6
                matchedApHint = "\(ap.airport) (\(ap.code))"
            } else if !c.country.isEmpty && (c.country == q || countryLow == low || c.countryCode == up || c.country.contains(q)) {
                bestScore = 7
            } else if c.name.contains(q)
                || enLow.contains(low)
                || aliasLows.contains(where: { $0.contains(low) })
                || (!compact.isEmpty && compact.count >= 3 && c.pinyin.contains(compact)) {
                bestScore = 8
            } else if let ap = containsApMatch {
                bestScore = 9
                matchedApHint = "\(ap.airport) (\(ap.code))"
            }

            if let sc = bestScore {
                let opt = matchedApHint != nil ? c.withMatchedAirport(matchedApHint) : c
                let hubRank = c.hub ? 0 : 1
                scored.append((sc, hubRank, idx, opt))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.hubRank != rhs.hubRank { return lhs.hubRank < rhs.hubRank }
            return lhs.order < rhs.order
        }

        return Array(scored.prefix(limit).map { $0.option })
    }
}

// MARK: - Snapshot Models (~/.flight-widget/latest.json)

struct FlightSnapshot: Codable {
    let schemaVersion: Int?
    let updatedAt: String
    let origin: OriginSnapshot
    let origins: [OriginEntry]?
    let explore: ExploreSnapshot
    let fixed: FixedSnapshot
    let bargains: BargainSnapshot?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case updatedAt = "updated_at"
        case origin, origins, explore, fixed, bargains
    }
}

struct OriginSnapshot: Codable {
    let code: String
    let name: String
    let mode: String
    let source: String
    let domestic: Bool?

    var sourceBadge: String {
        OriginSnapshot.badge(for: source)
    }

    static func badge(for source: String) -> String {
        switch source {
        case "corelocation": return "系统定位"
        case "manual": return "已锁定"
        case "ip": return "IP定位"
        case "extra": return "自选"
        default: return "默认"
        }
    }
}

struct OriginEntry: Codable, Identifiable, Equatable {
    let code: String
    let name: String
    let source: String
    let domestic: Bool?

    var id: String { code }
}

struct ProviderQuote: Codable, Identifiable, Equatable {
    let provider: String
    let label: String
    let price: Double
    let isDirect: Bool?
    let durationMin: Int?
    let airline: String?
    let flightNo: String?
    let source: String?
    let jumpUrl: String?

    var id: String { provider }

    enum CodingKeys: String, CodingKey {
        case provider, label, price
        case isDirect = "is_direct"
        case durationMin = "duration_min"
        case airline
        case flightNo = "flight_no"
        case source
        case jumpUrl = "jump_url"
    }
}

struct OriginOffer: Codable, Identifiable, Equatable {
    let origin: String
    let originName: String
    let status: String?
    let price: Double?
    let focusPrice: Double?
    let directMin: Double?
    let isDirect: Bool?
    let airline: String?
    let flightNo: String?
    let departTime: String?
    let arriveTime: String?
    let durationMin: Int?
    let departDate: String?
    let returnDate: String?
    let source: String?
    let providerQuotes: [ProviderQuote]?
    let jumpUrl: String?
    let isStale: Bool
    let lastValidAt: String?
    let belowThreshold: Bool?
    let delta: Double?
    let avg7d: Double?
    let avg30d: Double?
    let min30d: Double?
    let is30dLow: Bool?
    let isGoodPrice: Bool?
    let cycleAvg: Double?
    let cycleMin: Double?
    let cycleMax: Double?
    let cycleDiffPct: Double?
    let cycleSource: String?
    let sparkline: [Double]?

    var id: String { origin }

    enum CodingKeys: String, CodingKey {
        case origin
        case originName = "origin_name"
        case status, price
        case focusPrice = "focus_price"
        case directMin = "direct_min"
        case isDirect = "is_direct"
        case airline
        case flightNo = "flight_no"
        case departTime = "depart_time"
        case arriveTime = "arrive_time"
        case durationMin = "duration_min"
        case departDate = "depart_date"
        case returnDate = "return_date"
        case source
        case providerQuotes = "provider_quotes"
        case jumpUrl = "jump_url"
        case isStale = "is_stale"
        case lastValidAt = "last_valid_at"
        case belowThreshold = "below_threshold"
        case delta
        case avg7d = "avg_7d"
        case avg30d = "avg_30d"
        case min30d = "min_30d"
        case is30dLow = "is_30d_low"
        case isGoodPrice = "is_good_price"
        case cycleAvg = "cycle_avg"
        case cycleMin = "cycle_min"
        case cycleMax = "cycle_max"
        case cycleDiffPct = "cycle_diff_pct"
        case cycleSource = "cycle_source"
        case sparkline
    }
}

struct AltDateOffer: Codable, Equatable {
    let departDate: String
    let returnDate: String?
    let price: Double

    enum CodingKeys: String, CodingKey {
        case departDate = "depart_date"
        case returnDate = "return_date"
        case price
    }
}

struct ExploreSnapshot: Codable {
    let windowDays: Int
    let tripType: String?
    let stayMinDays: Int?
    let stayMaxDays: Int?
    let intervalHours: Double
    let updatedAt: String
    let items: [ExploreItem]

    var isRoundTrip: Bool { (tripType ?? "roundtrip") == "roundtrip" }

    enum CodingKeys: String, CodingKey {
        case windowDays = "window_days"
        case tripType = "trip_type"
        case stayMinDays = "stay_min_days"
        case stayMaxDays = "stay_max_days"
        case intervalHours = "interval_hours"
        case updatedAt = "updated_at"
        case items
    }
}

struct ExploreItem: Codable, Identifiable {
    let routeKey: String
    let to: String
    let toName: String
    let tripType: String?
    let bestOrigin: String?
    let bestOriginName: String?
    let originOffers: [OriginOffer]?
    let status: String
    let price: Double?
    let departDate: String?
    let returnDate: String?
    let altDates: [AltDateOffer]?
    let threshold: Double?
    let source: String?
    let providerQuotes: [ProviderQuote]?
    let jumpUrl: String?
    let isStale: Bool
    let lastValidAt: String?
    let belowThreshold: Bool
    let delta: Double?
    let avg7d: Double?
    let avg30d: Double?
    let min30d: Double?
    let is30dLow: Bool
    let isGoodPrice: Bool?
    let cycleAvg: Double?
    let cycleMin: Double?
    let cycleMax: Double?
    let cycleDiffPct: Double?
    let cycleSource: String?
    let sparkline: [Double]

    var id: String { routeKey }

    enum CodingKeys: String, CodingKey {
        case routeKey = "route_key"
        case to
        case toName = "to_name"
        case tripType = "trip_type"
        case bestOrigin = "best_origin"
        case bestOriginName = "best_origin_name"
        case originOffers = "origin_offers"
        case status, price
        case departDate = "depart_date"
        case returnDate = "return_date"
        case altDates = "alt_dates"
        case threshold, source
        case providerQuotes = "provider_quotes"
        case jumpUrl = "jump_url"
        case isStale = "is_stale"
        case lastValidAt = "last_valid_at"
        case belowThreshold = "below_threshold"
        case delta
        case avg7d = "avg_7d"
        case avg30d = "avg_30d"
        case min30d = "min_30d"
        case is30dLow = "is_30d_low"
        case isGoodPrice = "is_good_price"
        case cycleAvg = "cycle_avg"
        case cycleMin = "cycle_min"
        case cycleMax = "cycle_max"
        case cycleDiffPct = "cycle_diff_pct"
        case cycleSource = "cycle_source"
        case sparkline
    }
}

struct FixedSnapshot: Codable {
    let intervalHours: Double
    let maxDurationMin: Int?
    let updatedAt: String
    let items: [FixedItem]

    enum CodingKeys: String, CodingKey {
        case intervalHours = "interval_hours"
        case maxDurationMin = "max_duration_min"
        case updatedAt = "updated_at"
        case items
    }
}

struct FixedItem: Codable, Identifiable {
    let routeKey: String
    let to: String
    let toName: String
    let date: String
    let returnDate: String?
    let tripType: String?
    let bestOrigin: String?
    let bestOriginName: String?
    let originOffers: [OriginOffer]?
    let cabin: String?
    let directOnly: Bool?
    let focusFlight: String?
    let focusPrice: Double?
    let maxDurationMin: Int?
    let threshold: Double?
    let status: String
    let price: Double?
    let directMin: Double?
    let isDirect: Bool?
    let airline: String?
    let flightNo: String?
    let departTime: String?
    let arriveTime: String?
    let durationMin: Int?
    let source: String?
    let providerQuotes: [ProviderQuote]?
    let jumpUrl: String?
    let isStale: Bool
    let lastValidAt: String?
    let belowThreshold: Bool
    let delta: Double?
    let avg7d: Double?
    let avg30d: Double?
    let min30d: Double?
    let is30dLow: Bool
    let isGoodPrice: Bool?
    let cycleAvg: Double?
    let cycleMin: Double?
    let cycleMax: Double?
    let cycleDiffPct: Double?
    let cycleSource: String?
    let sparkline: [Double]

    var id: String { routeKey }

    enum CodingKeys: String, CodingKey {
        case routeKey = "route_key"
        case to
        case toName = "to_name"
        case date
        case returnDate = "return_date"
        case tripType = "trip_type"
        case bestOrigin = "best_origin"
        case bestOriginName = "best_origin_name"
        case originOffers = "origin_offers"
        case cabin
        case directOnly = "direct_only"
        case focusFlight = "focus_flight"
        case focusPrice = "focus_price"
        case maxDurationMin = "max_duration_min"
        case threshold, status, price
        case directMin = "direct_min"
        case isDirect = "is_direct"
        case airline
        case flightNo = "flight_no"
        case departTime = "depart_time"
        case arriveTime = "arrive_time"
        case durationMin = "duration_min"
        case source
        case providerQuotes = "provider_quotes"
        case jumpUrl = "jump_url"
        case isStale = "is_stale"
        case lastValidAt = "last_valid_at"
        case belowThreshold = "below_threshold"
        case delta
        case avg7d = "avg_7d"
        case avg30d = "avg_30d"
        case min30d = "min_30d"
        case is30dLow = "is_30d_low"
        case isGoodPrice = "is_good_price"
        case cycleAvg = "cycle_avg"
        case cycleMin = "cycle_min"
        case cycleMax = "cycle_max"
        case cycleDiffPct = "cycle_diff_pct"
        case cycleSource = "cycle_source"
        case sparkline
    }
}

struct BargainDateWindow: Codable, Equatable {
    let departDate: String
    let returnDate: String
    let tripType: String

    enum CodingKeys: String, CodingKey {
        case departDate = "depart_date"
        case returnDate = "return_date"
        case tripType = "trip_type"
    }
}

struct BargainSnapshot: Codable {
    let enabled: Bool?
    let scope: String?
    let maxItems: Int?
    let maxPriceIntl: Double?
    let maxPriceDomestic: Double?
    let minDiscountPct: Double?
    let verifyFlyai: Bool?
    let dateWindows: [BargainDateWindow]?
    let updatedAt: String?
    let byOrigin: [String: [BargainItem]]?

    var effectiveEnabled: Bool { enabled ?? true }
    var effectiveScope: String { scope ?? "intl" }

    enum CodingKeys: String, CodingKey {
        case enabled, scope
        case maxItems = "max_items"
        case maxPriceIntl = "max_price_intl"
        case maxPriceDomestic = "max_price_domestic"
        case minDiscountPct = "min_discount_pct"
        case verifyFlyai = "verify_flyai"
        case dateWindows = "date_windows"
        case updatedAt = "updated_at"
        case byOrigin = "by_origin"
    }
}

struct BargainItem: Codable, Identifiable, Equatable {
    let id: String
    let origin: String
    let originName: String
    let to: String
    let toName: String
    let country: String?
    let isIntl: Bool?
    let departDate: String
    let returnDate: String?
    let tripType: String?
    let price: Double
    let bargainKind: String
    let bargainTag: String
    let cycleAvg: Double?
    let cycleMin: Double?
    let cycleMax: Double?
    let cycleDiffPct: Double?
    let distanceKm: Double?
    let verified: Bool?
    let isDirect: Bool?
    let airline: String?
    let flightNo: String?
    let departTime: String?
    let durationMin: Int?
    let source: String?
    let jumpUrl: String?

    var isRoundTrip: Bool {
        if let t = tripType { return t == "roundtrip" && !(returnDate ?? "").isEmpty }
        return !(returnDate ?? "").isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case id, origin
        case originName = "origin_name"
        case to
        case toName = "to_name"
        case country
        case isIntl = "is_intl"
        case departDate = "depart_date"
        case returnDate = "return_date"
        case tripType = "trip_type"
        case price
        case bargainKind = "bargain_kind"
        case bargainTag = "bargain_tag"
        case cycleAvg = "cycle_avg"
        case cycleMin = "cycle_min"
        case cycleMax = "cycle_max"
        case cycleDiffPct = "cycle_diff_pct"
        case distanceKm = "distance_km"
        case verified
        case isDirect = "is_direct"
        case airline
        case flightNo = "flight_no"
        case departTime = "depart_time"
        case durationMin = "duration_min"
        case source
        case jumpUrl = "jump_url"
    }
}

// MARK: - Config Models (~/.flight-widget/config.json)

struct WidgetConfig: Codable, Equatable {
    var originMode: String
    var manualOrigin: String
    var manualOrigins: [String]?
    var extraOrigins: [String]?
    var fallbackOrigin: String
    var resolvedOrigin: String
    var resolvedOriginName: String
    var resolvedOriginSource: String
    var resolvedAt: String?
    var explore: ExploreConfig
    var fixed: FixedConfig
    var notifications: NotificationConfig
    var bargains: BargainConfig?

    var effectiveBargains: BargainConfig {
        bargains ?? BargainConfig.defaultValue
    }

    enum CodingKeys: String, CodingKey {
        case originMode = "origin_mode"
        case manualOrigin = "manual_origin"
        case manualOrigins = "manual_origins"
        case extraOrigins = "extra_origins"
        case fallbackOrigin = "fallback_origin"
        case resolvedOrigin = "resolved_origin"
        case resolvedOriginName = "resolved_origin_name"
        case resolvedOriginSource = "resolved_origin_source"
        case resolvedAt = "resolved_at"
        case explore, fixed, notifications, bargains
    }

    var effectivePrimaryOriginCode: String {
        if originMode == "manual" {
            let list = resolvedManualOrigins
            return list.first ?? manualOrigin
        }
        return resolvedOrigin.isEmpty ? fallbackOrigin : resolvedOrigin
    }

    var resolvedManualOrigins: [String] {
        var seen = Set<String>()
        var out: [String] = []
        let raw = (manualOrigins?.isEmpty == false) ? manualOrigins! : [manualOrigin]
        for item in raw {
            let code = AirportCatalog.shared.normalize(item).code
            if !seen.contains(code) {
                seen.insert(code)
                out.append(code)
            }
        }
        return out.isEmpty ? ["SZX"] : out
    }

    var resolvedExtraOrigins: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in (extraOrigins ?? []) {
            let code = AirportCatalog.shared.normalize(item).code
            if !seen.contains(code) {
                seen.insert(code)
                out.append(code)
            }
        }
        return out
    }

    var activeOriginCodes: [String] {
        if originMode == "manual" {
            return resolvedManualOrigins
        }
        var seen = Set<String>()
        var out: [String] = []
        let primary = AirportCatalog.shared.normalize(effectivePrimaryOriginCode).code
        seen.insert(primary)
        out.append(primary)
        for c in resolvedExtraOrigins where !seen.contains(c) {
            seen.insert(c)
            out.append(c)
        }
        return out
    }

    var activeOriginNames: [String] {
        activeOriginCodes.map { AirportCatalog.shared.displayName(for: $0) }
    }

    var primarySourceBadge: String {
        if originMode == "manual" {
            return activeOriginCodes.count > 1 ? "多选" : "已锁定"
        }
        return OriginSnapshot.badge(for: resolvedOriginSource)
    }
}

struct ExploreConfig: Codable, Equatable {
    var windowDays: Int
    var tripType: String?
    var stayMinDays: Int?
    var stayMaxDays: Int?
    var intervalHours: Double
    var destinations: [ExploreDestinationConfig]

    var effectiveTripType: String { tripType ?? "roundtrip" }
    var effectiveStayMin: Int { stayMinDays ?? 3 }
    var effectiveStayMax: Int { stayMaxDays ?? 7 }

    enum CodingKeys: String, CodingKey {
        case windowDays = "window_days"
        case tripType = "trip_type"
        case stayMinDays = "stay_min_days"
        case stayMaxDays = "stay_max_days"
        case intervalHours = "interval_hours"
        case destinations
    }
}

struct ExploreDestinationConfig: Codable, Identifiable, Equatable {
    var code: String
    var name: String
    var threshold: Double?

    var id: String { code }
}

struct FixedConfig: Codable, Equatable {
    var intervalHours: Double
    var defaultTripType: String?
    var defaultStayDays: Int?
    var maxDurationMin: Int?
    var routes: [FixedRouteConfig]

    var effectiveMaxDurationMin: Int { maxDurationMin ?? 0 }

    enum CodingKeys: String, CodingKey {
        case intervalHours = "interval_hours"
        case defaultTripType = "default_trip_type"
        case defaultStayDays = "default_stay_days"
        case maxDurationMin = "max_duration_min"
        case routes
    }
}

struct FixedRouteConfig: Codable, Identifiable, Equatable {
    var to: String
    var toName: String
    var date: String
    var returnDate: String
    var tripType: String?
    var cabin: String
    var directOnly: Bool
    var focusFlight: String
    var threshold: Double?
    var maxDurationMin: Int? = nil

    var id: String {
        "\(to)-\(date)-\(returnDate)-\(directOnly ? "d" : "a")-\(focusFlight)"
    }

    var isRoundTrip: Bool {
        if let t = tripType { return t == "roundtrip" }
        return !returnDate.isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case to
        case toName = "to_name"
        case date
        case returnDate = "return_date"
        case tripType = "trip_type"
        case cabin
        case directOnly = "direct_only"
        case focusFlight = "focus_flight"
        case threshold
        case maxDurationMin = "max_duration_min"
    }
}

struct NotificationConfig: Codable, Equatable {
    var enabled: Bool
    var cooldownHours: Double

    enum CodingKeys: String, CodingKey {
        case enabled
        case cooldownHours = "cooldown_hours"
    }
}

struct BargainConfig: Codable, Equatable {
    var enabled: Bool
    var scope: String
    var maxItems: Int
    var maxPriceIntl: Double
    var maxPriceDomestic: Double
    var minDiscountPct: Double
    var verifyFlyai: Bool
    var maxDurationMin: Int
    var excludeCities: [String]?

    static let defaultValue = BargainConfig(
        enabled: true,
        scope: "intl",
        maxItems: 3,
        maxPriceIntl: 1600,
        maxPriceDomestic: 650,
        minDiscountPct: 20.0,
        verifyFlyai: false,
        maxDurationMin: 720,
        excludeCities: []
    )

    static func scopeLabel(_ scope: String) -> String {
        switch scope {
        case "all": return "全部"
        case "domestic": return "国内"
        default: return "境外"
        }
    }

    static func scopeLongLabel(_ scope: String) -> String {
        switch scope {
        case "all": return "国内+境外"
        case "domestic": return "仅国内"
        default: return "仅境外/港澳台"
        }
    }

    enum CodingKeys: String, CodingKey {
        case enabled, scope
        case maxItems = "max_items"
        case maxPriceIntl = "max_price_intl"
        case maxPriceDomestic = "max_price_domestic"
        case minDiscountPct = "min_discount_pct"
        case verifyFlyai = "verify_flyai"
        case maxDurationMin = "max_duration_min"
        case excludeCities = "exclude_cities"
    }
}

// MARK: - Formatting Helpers

enum Formatters {
    static let isoLocal: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static let ymd: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private static let decimalFormatter: NumberFormatter = {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        nf.maximumFractionDigits = 0
        return nf
    }()

    static func price(_ value: Double?) -> String {
        guard let value else { return "--" }
        let num = Int(value.rounded())
        let formatted = decimalFormatter.string(from: NSNumber(value: num)) ?? "\(num)"
        return "¥\(formatted)"
    }

    static func mmdd(_ ymdStr: String?) -> String {
        guard let ymdStr, !ymdStr.isEmpty else { return "--" }
        if ymdStr.count >= 10 {
            let start = ymdStr.index(ymdStr.startIndex, offsetBy: 5)
            let end = ymdStr.index(ymdStr.startIndex, offsetBy: 10)
            return String(ymdStr[start..<end])
        }
        return ymdStr
    }

    static func shortDate(_ ymdStr: String?) -> String {
        guard let ymdStr, !ymdStr.isEmpty else { return "--" }
        guard let d = ymd.date(from: ymdStr) else {
            return mmdd(ymdStr)
        }
        let cal = Calendar.current
        let m = cal.component(.month, from: d)
        let day = cal.component(.day, from: d)
        let wd = cal.component(.weekday, from: d)
        let wdNames = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let wdText = (wd >= 1 && wd <= 7) ? wdNames[wd] : ""
        return String(format: "%02d-%02d %@", m, day, wdText)
    }

    static func dateRange(_ depStr: String?, _ retStr: String?, includeDays: Bool = false) -> String {
        guard let depStr, !depStr.isEmpty else { return "--" }
        guard let retStr, !retStr.isEmpty else {
            return shortDate(depStr)
        }
        let base = "\(mmdd(depStr))~\(mmdd(retStr))"
        if includeDays, let d1 = ymd.date(from: depStr), let d2 = ymd.date(from: retStr) {
            let days = max(1, (Calendar.current.dateComponents([.day], from: d1, to: d2).day ?? 0) + 1)
            return "\(base) (\(days)天)"
        }
        return base
    }

    static func duration(_ minutes: Int?) -> String? {
        guard let m = minutes, m > 0 else { return nil }
        let h = m / 60
        let rem = m % 60
        if h > 0 && rem > 0 { return "\(h)h\(rem)m" }
        if h > 0 { return "\(h)h" }
        return "\(rem)m"
    }

    static func relativeTime(_ isoStr: String?, now: Date = Date()) -> String {
        guard let isoStr, !isoStr.isEmpty, let date = isoLocal.date(from: isoStr) else {
            return "尚未更新"
        }
        let secs = max(0, Int(now.timeIntervalSince(date)))
        if secs < 60 { return "刚刚更新" }
        if secs < 3600 { return "\(secs / 60) 分钟前" }
        if secs < 86400 { return "\(secs / 3600) 小时前" }
        return "\(secs / 86400) 天前"
    }

    static func shortTime(_ isoStr: String?) -> String {
        guard let isoStr, isoStr.count >= 16 else { return "" }
        let start = isoStr.index(isoStr.startIndex, offsetBy: 11)
        let end = isoStr.index(isoStr.startIndex, offsetBy: 16)
        return String(isoStr[start..<end])
    }
}
