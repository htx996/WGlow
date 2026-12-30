import SwiftUI
import HyperionCore

struct WLEDEffectSection: View {
    let info: WLEDDeviceInfo
    let selectedEffect: Int?
    let select: (Int) -> Void
    private final class Filter: ObservableObject {
        @Published var query = "" {
            didSet { if page != nil { page = nil } }
        }
        @Published var page: Int?
    }
    @StateObject private var filter = Filter()
    private let pageSize = 24

    var body: some View {
        let results = info.effects.matchingEffects(filter.query)
        let pageCount = (results.count + pageSize - 1) / pageSize
        // Use the index in the filtered list. WLED can omit reserved effect numbers.
        let initialPage = filter.query.isEmpty ? results.page(containingEffect: selectedEffect, pageSize: pageSize) : 0
        let page = min(filter.page ?? initialPage, max(0, pageCount - 1))
        let items = results.dropFirst(page * pageSize).prefix(pageSize)
        VStack(alignment: .leading, spacing: 10) {
            Text("WLED 特效（\(info.effects.count) 个） · 选择特效会暂停同步")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 10)
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField("搜索特效", text: $filter.query, prompt: Text("按名称或编号搜索，例如 #66"))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("搜索特效")
                        .labelsHidden()
                    if !filter.query.isEmpty {
                        Text("\(results.count) 个结果").foregroundStyle(.secondary).fixedSize()
                        Button("清除搜索", systemImage: "xmark.circle.fill") { filter.query = "" }
                            .buttonStyle(.borderless)
                            .labelStyle(.iconOnly)
                            .help("清除搜索")
                    }
                }
                Divider()
                if pageCount > 1 {
                    HStack {
                        Button("上一页", systemImage: "chevron.left") { filter.page = page - 1 }
                            .disabled(page == 0)
                        Spacer()
                        Picker("特效页码", selection: Binding(get: { page }, set: { filter.page = $0 })) {
                            ForEach(0..<pageCount, id: \.self) { index in
                                Text("第 \(index + 1) 页，共 \(pageCount) 页").tag(index)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Spacer()
                        Button {
                            filter.page = page + 1
                        } label: {
                            HStack(spacing: 4) {
                                Text("下一页")
                                Image(systemName: "chevron.right").accessibilityHidden(true)
                            }
                        }
                        .disabled(page + 1 >= pageCount)
                    }
                    Divider()
                }
                if results.isEmpty {
                    Text("未找到匹配的特效。").foregroundStyle(.secondary)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 184), spacing: 6)], spacing: 6) {
                        ForEach(items) { effect in
                            let selected = selectedEffect == effect.id
                            Button {
                                select(effect.id)
                            } label: {
                                HStack(spacing: 5) {
                                    Text("#\(effect.id)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        .frame(width: 31, alignment: .leading)
                                    Text(effect.name).lineLimit(2).multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.tint)
                                        .opacity(selected ? 1 : 0)
                                        .feedback(for: selected)
                                        .accessibilityHidden(true)
                                }
                                .frame(maxWidth: .infinity, minHeight: 22)
                            }
                            .buttonStyle(.bordered)
                            .accessibilityLabel("\(effect.name)，编号 \(effect.id)")
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .help("#\(effect.id) \(effect.name)")
                        }
                    }
                }
            }
            .effectPanel()
        }
    }
}
