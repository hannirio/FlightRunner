import SwiftUI

/// Reusable global city & airport search bar with instant local matching,
/// debounced online autocomplete, rich dropdown rows, keyboard navigation, and empty-state feedback.
struct CitySearchField: View {
    let placeholder: String
    @Binding var query: String
    @Binding var selectedCity: CityOption?
    var existingCodes: Set<String> = []
    var actionButtonTitle: String? = nil
    var maxDropdownHeight: CGFloat = 186
    var onSelect: (CityOption) -> Void

    @StateObject private var service = CitySearchService()
    @FocusState private var isFieldFocused: Bool
    @State private var isDropdownOpen: Bool = false
    @State private var highlightedIndex: Int = 0
    @State private var hoveredCode: String? = nil
    @State private var errorHint: String? = nil
    @State private var isResolvingSubmit: Bool = false
    @State private var suppressNextQueryChange: Bool = false

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var shouldShowDropdown: Bool {
        isDropdownOpen && !trimmedQuery.isEmpty && (selectedCity == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                searchInputBox

                if let btnTitle = actionButtonTitle {
                    Button(btnTitle) {
                        submitCurrentInput()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(trimmedQuery.isEmpty || isResolvingSubmit)
                }
            }

            if let err = errorHint {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                    Text(err)
                        .font(.system(size: 11))
                }
                .foregroundStyle(.orange)
                .transition(.opacity)
            }

            if shouldShowDropdown {
                dropdownPanel
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .onChange(of: query) { _, newValue in
            errorHint = nil
            if suppressNextQueryChange {
                suppressNextQueryChange = false
                return
            }
            if let sel = selectedCity, newValue != sel.name && newValue != "\(sel.name) (\(sel.code))" {
                selectedCity = nil
            }
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                isDropdownOpen = false
                highlightedIndex = 0
                service.reset()
            } else {
                isDropdownOpen = true
                highlightedIndex = 0
                service.updateQuery(trimmed, limit: 10)
            }
        }
        .onChange(of: service.results) { _, newResults in
            if highlightedIndex >= newResults.count {
                highlightedIndex = max(0, newResults.count - 1)
            }
        }
    }

    // MARK: - Search Input Box (always left-aligned even inside .formStyle(.grouped))

    private var searchInputBox: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isFieldFocused ? Color.accentColor : .secondary)

            TextField("", text: $query, prompt: Text(placeholder))
                .textFieldStyle(.plain)
                .labelsHidden()
                .font(.system(size: 12.5))
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .focused($isFieldFocused)
                .onSubmit {
                    submitCurrentInput()
                }
                .onKeyPress(.downArrow) {
                    guard shouldShowDropdown, !service.results.isEmpty else { return .ignored }
                    highlightedIndex = min(service.results.count - 1, highlightedIndex + 1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    guard shouldShowDropdown, !service.results.isEmpty else { return .ignored }
                    highlightedIndex = max(0, highlightedIndex - 1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard isDropdownOpen else { return .ignored }
                    isDropdownOpen = false
                    return .handled
                }

            if let chosen = selectedCity {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.green)
                    Text(chosen.code)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.accentColor.opacity(0.14))
                .clipShape(Capsule())
            }

            if service.isSearchingOnline || isResolvingSubmit {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.8)
            }

            if !query.isEmpty {
                Button {
                    query = ""
                    selectedCity = nil
                    errorHint = nil
                    isDropdownOpen = false
                    service.reset()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清空搜索")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.85))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    isFieldFocused ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.18),
                    lineWidth: isFieldFocused ? 1.5 : 0.8
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    // MARK: - Dropdown Panel

    private var dropdownPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !service.results.isEmpty {
                HStack(spacing: 6) {
                    Text(service.isSearchingOnline ? "已匹配 \(service.results.count) 项 · 正在联网补充更多城市…" : "共 \(service.results.count) 个匹配城市（↑↓ 选择，回车确认）")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("收起") {
                        isDropdownOpen = false
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.04))

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(service.results.enumerated()), id: \.element.id) { idx, city in
                            resultRow(city: city, isHighlighted: idx == highlightedIndex)
                                .onHover { hovering in
                                    hoveredCode = hovering ? city.code : (hoveredCode == city.code ? nil : hoveredCode)
                                    if hovering {
                                        highlightedIndex = idx
                                    }
                                }
                        }
                    }
                    .padding(4)
                }
                .frame(maxHeight: maxDropdownHeight)
            } else if service.isSearchingOnline {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("本地词库未收录「\(trimmedQuery)」，正在联网搜索全球机场…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Image(systemName: service.onlineFailed ? "wifi.exclamationmark" : "magnifyingglass")
                            .font(.system(size: 11.5))
                            .foregroundStyle(service.onlineFailed ? .orange : .secondary)
                        Text(service.onlineFailed
                             ? "联网补全暂时不可用，本地未找到「\(trimmedQuery)」"
                             : "未找到「\(trimmedQuery)」对应的城市或机场")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Button("重试联网") {
                            service.updateQuery(trimmedQuery, limit: 10, forceOnline: true)
                        }
                        .font(.system(size: 11))
                        .buttonStyle(.link)
                    }
                    Text("提示：支持中文/英文/拼音（如 内罗毕 / Nairobi / nlb）、国家名（如 肯尼亚），或直接输入 3 位 IATA 三字码（如 NBO）")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.8)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .shadow(color: Color.black.opacity(0.12), radius: 6, x: 0, y: 2)
    }

    private func resultRow(city: CityOption, isHighlighted: Bool) -> some View {
        let alreadyAdded = existingCodes.contains(city.code)
        let airportDetail = city.matchedAirport ?? (city.airportSummary != city.name ? city.airportSummary : "")

        return Button {
            chooseCity(city)
        } label: {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(city.name)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        if !city.subtitleText.isEmpty {
                            Text(city.subtitleText)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    if !airportDetail.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "airplane")
                                .font(.system(size: 9))
                            Text(city.matchedAirport != nil ? "匹配机场：\(airportDetail)" : airportDetail)
                                .font(.system(size: 10.5))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.tertiary)
                    }
                }

                Spacer(minLength: 4)

                if alreadyAdded {
                    Text("已添加")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.green.opacity(0.14))
                        .clipShape(Capsule())
                }

                if city.isOnline {
                    HStack(spacing: 2) {
                        Image(systemName: "globe")
                            .font(.system(size: 8.5))
                        Text("在线")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(.cyan)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(Color.cyan.opacity(0.14))
                    .clipShape(Capsule())
                }

                Text(city.code)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(isHighlighted ? .white : Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(isHighlighted ? Color.accentColor : Color.accentColor.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(
                isHighlighted
                    ? Color.accentColor.opacity(0.16)
                    : (hoveredCode == city.code ? Color.primary.opacity(0.06) : Color.clear)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Selection & Submission

    private func chooseCity(_ city: CityOption) {
        AirportCatalog.shared.registerOnlineCity(city)
        errorHint = nil
        isDropdownOpen = false
        if actionButtonTitle != nil {
            // Immediate-action mode (origin tab): invoke callback directly and clear input
            suppressNextQueryChange = true
            query = ""
            selectedCity = nil
            service.reset()
            onSelect(city)
        } else {
            // Picker mode (explore / fixed tabs): fill selected city cleanly and wait for form submit
            suppressNextQueryChange = true
            selectedCity = city
            query = city.name
            service.reset()
            onSelect(city)
        }
    }

    private func submitCurrentInput() {
        let q = trimmedQuery
        guard !q.isEmpty else { return }

        if let sel = selectedCity {
            chooseCity(sel)
            return
        }

        if shouldShowDropdown && !service.results.isEmpty {
            let idx = min(max(0, highlightedIndex), service.results.count - 1)
            chooseCity(service.results[idx])
            return
        }

        if let exact = AirportCatalog.shared.resolveExact(q) {
            chooseCity(exact)
            return
        }

        // Trigger immediate async online resolution so pasting an unlisted city + pressing Enter still works
        isResolvingSubmit = true
        errorHint = nil
        Task { @MainActor in
            let resolved = await service.resolveDirectly(q)
            self.isResolvingSubmit = false
            guard self.trimmedQuery == q else { return }
            if let hit = resolved {
                self.chooseCity(hit)
            } else {
                self.errorHint = "未识别「\(q)」，请从搜索列表选择或输入 3 位 IATA 三字码（如 NBO）"
                self.isDropdownOpen = true
            }
        }
    }
}
