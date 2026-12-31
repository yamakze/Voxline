import SwiftUI
import VoxlineTranslation

// MARK: - Icon Badge
struct IconBadge: View {
    let systemName: String
    let tint: Color
    var size: CGFloat = 42
    var cornerRadius: CGFloat = 10

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(LinearGradient(colors: [tint.opacity(0.20), tint.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(tint.opacity(0.24), lineWidth: 0.8))
            Image(systemName: systemName)
                .symbolRenderingMode(.hierarchical)
                .font(.system(size: size * 0.44, weight: .medium))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
    }
}

extension View {
    func settingsCard() -> some View { padding(16).settingsGroup() }

    func attributeBadge(_ tint: Color = .secondary) -> some View {
        font(.caption2.weight(.semibold)).foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(tint.opacity(0.12), in: .capsule)
    }

    func settingsGroup(iOSCornerRadius: CGFloat = 12) -> some View {
        #if os(macOS)
        background(Color.voxlineControlBackground, in: .rect(cornerRadius: 12))
        #else
        nativeControlSurface(cornerRadius: iOSCornerRadius)
        #endif
    }
}

#if os(macOS)
enum SettingsWidth {
    static let form: CGFloat = 680
    static let management: CGFloat = 800
}
#endif

struct ServiceList<Item: Identifiable, Row: View, Status: View, Header: View>: View {
    let items: [Item]
    @ViewBuilder let row: (Item) -> Row
    @ViewBuilder let status: Status
    @ViewBuilder let header: Header

    var body: some View {
        #if os(macOS)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                status
                if !items.isEmpty {
                    VStack(alignment: .leading, spacing: 18) {
                        header.padding(.horizontal, 14).padding(.top, 10)
                        LazyVStack(spacing: 0) {
                            // Service rows are not whole-row click targets; only their inner controls act, so omit row-wide hover chrome.
                            ForEach(items) { item in
                                row(item).padding(.horizontal, 14).padding(.vertical, 12)
                                if item.id != items.last?.id {
                                    Divider().opacity(0.55).padding(.horizontal, 14)
                                }
                            }
                        }
                    }
                    .modifier(WorkspaceListSurface())
                } else {
                    header
                }
            }
            .frame(maxWidth: WorkspaceListSurface.maxWidth).workspacePageInsets()
        }
        #else
        List {
            status
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            Section {
                ForEach(items) { item in row(item).padding(.vertical, 6) }
            }
        }
        .listStyle(.insetGrouped)
        #endif
    }
}

// MARK: - Shared Service Settings Scaffold
protocol ServiceDisplay: Identifiable, Codable, Sendable where ID == UUID {
    var name: String { get }
    var modelID: String { get }
    var baseURL: URL { get }
}

extension TranslationServiceConfig: ServiceDisplay {}
extension CloudTranscriptionServiceConfig: ServiceDisplay {}

struct ServiceListScaffold<Service: ServiceDisplay, Editor: View>: View {
    let title: String
    let emptyTitle: String
    let emptyDescription: String
    let emptyIcon: String
    let addButtonTitle: String
    let referencedBannerText: String
    let deleteTitle: String
    let errorTitle: String
    let icon: String
    let tint: Color
    let store: ServiceStore<Service>
    let referencedService: Service?
    var protocolLabel: ((Service) -> String)? = nil
    var onBindService: ((Service) throws -> Void)? = nil
    @ViewBuilder let editor: (Service?) -> Editor
    @State private var adding = false
    @State private var editing: Service?
    @State private var deleting: Service?
    @State private var errorMessage: String?

    var body: some View {
        let busy = store.isLoading || store.isSaving
        ServiceList(items: store.services, row: serviceRow) {
            if let referencedService, !store.services.contains(where: { $0.id == referencedService.id }) {
                HStack(spacing: 10) {
                    InlineBanner(referencedBannerText, tone: .accent)
                    Button(L("配置此服务")) { editing = referencedService }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            if store.isLoading {
                ProgressView(L("正在读取服务…")).frame(maxWidth: .infinity).padding(.vertical, 20)
            }
            if let error = store.errorMessage {
                HStack {
                    InlineBanner(error).textSelection(.enabled)
                    Button(L("重试")) { Task { await store.load() } }.disabled(busy)
                }
            }
            if store.services.isEmpty && !store.isLoading && store.errorMessage == nil {
                ContentUnavailableView {
                    Label(emptyTitle, systemImage: emptyIcon)
                } description: {
                    Text(emptyDescription)
                } actions: {
                    Button { adding = true } label: {
                        Label(addButtonTitle, systemImage: "plus").labelStyle(.titleAndIcon)
                    }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .buttonStyle(.borderedProminent).disabled(busy)
                }
                .padding(.vertical, 60).frame(maxWidth: .infinity)
            }
        } header: {
            #if os(macOS)
            if !store.services.isEmpty {
                HStack {
                    Text(L("已配置服务")).font(.headline).foregroundStyle(.secondary)
                    Spacer()
                    Button { adding = true } label: { Label(L("添加服务"), systemImage: "plus") }.keyboardShortcut("n", modifiers: [.command, .shift])
                        .buttonStyle(.borderedProminent).controlSize(.small).disabled(busy)
                }
            }
            #endif
        }
        #if os(iOS)
        .navigationTitle(title)
        .toolbar {
            if !store.services.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(L("添加服务"), systemImage: "plus") { adding = true }
                        .keyboardShortcut("n", modifiers: [.command, .shift]).disabled(busy)
                }
            }
        }
        #endif
        .sheet(isPresented: $adding) { editor(nil) }
        .sheet(item: $editing) { editor($0) }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { service in
            Button(L("删除服务"), role: .destructive) {
                Task {
                    do { try await store.remove(id: service.id) }
                    catch { errorMessage = error.localizedDescription }
                }
            }
            Button(L("取消"), role: .cancel) {}
        } message: { _ in Text(L("将从本设备删除该服务配置及钥匙串密钥。")) }
        .errorAlert(errorTitle, message: $errorMessage)
    }

    private func serviceRow(_ service: Service) -> some View {
        let hasCredential = store.credentialPresence[service.id] == true
        #if os(macOS)
        let layout = AnyLayout(HStackLayout(spacing: 14))
        #else
        let layout = AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        #endif
        return layout {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: 16)).foregroundStyle(tint).frame(width: 20)
                VStack(alignment: .leading, spacing: 4) {
                    Text(service.name).font(.headline)
                    HStack(spacing: 8) {
                        if let protocolLabel {
                            Text(protocolLabel(service)).attributeBadge(.blue)
                        }
                        Text(service.modelID).monospaced().attributeBadge()
                    }
                    Text(service.baseURL.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Label(hasCredential ? L("已存入钥匙串") : L("无密钥"), systemImage: hasCredential ? "key.fill" : "key.slash")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            #if os(macOS)
            Spacer()
            #endif
            HStack(spacing: 8) {
                if let onBindService {
                    let bound = referencedService?.id == service.id
                    Button(bound ? L("已绑定") : L("使用")) {
                        do { try onBindService(service) } catch { errorMessage = error.localizedDescription }
                    }
                    .disabled(bound || store.isLoading || store.isSaving)
                }
                Button(L("编辑")) { editing = service }
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        .contextMenu {
            Button(L("删除"), systemImage: "trash", role: .destructive) { deleting = service }
                .disabled(store.isLoading || store.isSaving)
        }
    }
}

// MARK: - Storage usage
struct StorageGroup<Content: View>: View {
    let title: String
    let count: Int
    let size: String?
    @ViewBuilder let content: () -> Content
    @State private var expanded = false

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack {
                    Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                        .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 10)
                    header
                }
                .padding(12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityRepresentation {
                DisclosureGroup(isExpanded: $expanded) { EmptyView() } label: { header }
            }
            if expanded { content().padding([.horizontal, .bottom], 12) }
        }
        .settingsGroup()
        #else
        DisclosureGroup(isExpanded: $expanded) {
            if expanded { content().padding(.top, 8) }
        } label: { header }
        .padding(12)
        .settingsGroup()
        #endif
    }

    private var header: some View {
        HStack {
            Text(title).font(.headline).foregroundStyle(Color.primary)
            if size != nil {
                Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(Color.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: .capsule).fixedSize()
            }
            Spacer(minLength: 4)
            if let size {
                Text(size).monospacedDigit().foregroundStyle(Color.secondary).fixedSize()
            } else {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        }
        .font(.subheadline)
    }
}

public struct StorageSegment: Identifiable {
    public var id: String { title }
    public let title: String
    public let byteCount: Int64
    public let color: Color
}

struct StorageBreakdownBar: View {
    let segments: [StorageSegment]

    var body: some View {
        let used = segments.filter { $0.byteCount > 0 }
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geometry in
                let available = max(0, geometry.size.width - CGFloat(max(0, used.count - 1)) * 2)
                let total = max(used.reduce(0.0) { $0 + Double($1.byteCount) }, 1)
                let widths = used.map { max(4, Double($0.byteCount) / total * available) }
                let scale = available / max(available, widths.reduce(0, +), 1)
                HStack(spacing: 2) {
                    ForEach(Array(used.enumerated()), id: \.element.id) { index, segment in
                        Capsule().fill(segment.color).frame(width: widths[index] * scale)
                    }
                }
            }
            .frame(height: 8)
            .background(Color.secondary.opacity(0.12), in: .capsule)
            .accessibilityHidden(true)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    ForEach(used) { segment in legend(segment, compact: true) }
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(used) { segment in legend(segment, compact: false) }
                }
            }
        }
    }

    private func legend(_ segment: StorageSegment, compact: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(segment.color).frame(width: 8, height: 8)
            Text(segment.title)
            if !compact { Spacer(minLength: 4) }
            Text(ByteCountFormatter.string(fromByteCount: segment.byteCount, countStyle: .file))
                .monospacedDigit().foregroundStyle(.secondary).fixedSize()
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Password visibility
public struct PasswordVisibilityField: View {
    public let title: String
    @Binding public var text: String
    private enum Field { case plain, secure }
    @FocusState private var focusedField: Field?
    @State private var isRevealed = false

    public init(_ title: String, text: Binding<String>) { self.title = title; _text = text }

    public var body: some View {
        HStack(spacing: 6) {
            Group {
                if isRevealed { TextField(title, text: $text).focused($focusedField, equals: .plain) }
                else { SecureField(title, text: $text).focused($focusedField, equals: .secure) }
            }
            .textFieldStyle(.roundedBorder)
            Button {
                isRevealed.toggle()
                focusedField = isRevealed ? .plain : .secure
            } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye").font(.body).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(isRevealed ? L("隐藏密钥") : L("显示明文密钥"))
        }
    }
}
