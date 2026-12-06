import SwiftUI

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
                .font(.system(size: size * 0.44, weight: .medium))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Shared Service Settings Scaffold
struct ServiceListScaffold<Service: Identifiable, CardContent: View>: View {
    let title: String
    let macTitle: String
    let emptyTitle: String
    let emptyDescription: String
    let emptyIcon: String
    let addButtonTitle: String
    let referencedBannerText: String?
    let services: [Service]
    let isLoading: Bool
    let isSaving: Bool
    let storeError: String?
    let onRetryLoad: () -> Void
    let onConfigureReferenced: () -> Void
    let onAdd: () -> Void
    @ViewBuilder let card: (Service) -> CardContent

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let banner = referencedBannerText {
                    HStack(spacing: 10) {
                        Image(systemName: "info.circle").foregroundStyle(.blue)
                        Text(banner).font(.subheadline)
                        Spacer()
                        Button(L("配置此服务"), action: onConfigureReferenced).buttonStyle(.bordered).controlSize(.small)
                    }
                    .padding(12).background(Color.blue.opacity(0.08), in: .rect(cornerRadius: 8))
                }
                if isLoading {
                    ProgressView(L("正在读取服务…")).frame(maxWidth: .infinity).padding(.vertical, 20)
                }
                if let error = storeError {
                    HStack {
                        Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                        Spacer()
                        Button(L("重试"), action: onRetryLoad).disabled(isLoading || isSaving)
                    }
                }
                if services.isEmpty {
                    ContentUnavailableView {
                        Label(emptyTitle, systemImage: emptyIcon)
                    } description: {
                        Text(emptyDescription)
                    } actions: {
                        Button(action: onAdd) { Label(addButtonTitle, systemImage: "plus") }
                            .buttonStyle(.borderedProminent).disabled(isLoading || isSaving)
                    }
                    .padding(.vertical, 60).frame(maxWidth: .infinity)
                } else {
                    HStack {
                        Text(L("已配置服务")).font(.headline).foregroundStyle(.secondary)
                        Spacer()
                        Button(action: onAdd) { Label(L("添加服务"), systemImage: "plus") }
                            .buttonStyle(.borderedProminent).controlSize(.small).disabled(isLoading || isSaving)
                    }
                    VStack(spacing: 12) { ForEach(services) { card($0) } }
                }
            }
            .padding(24)
        }
        #if os(iOS)
        .navigationTitle(title)
        #else
        .toolbar { ToolbarItem(placement: .navigation) { Text(macTitle).font(.headline) } }
        #endif
    }
}

struct ServiceCardRow<Badges: View, Actions: View>: View {
    let icon: String
    let tint: Color
    let name: String
    let urlString: String
    let hasCredential: Bool
    @ViewBuilder let badges: () -> Badges
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            IconBadge(systemName: icon, tint: tint)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(name).font(.headline)
                    badges()
                }
                Text(urlString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 6) {
                    Image(systemName: hasCredential ? "key.fill" : "key.slash")
                        .font(.caption2).foregroundStyle(hasCredential ? .green : .secondary)
                    Text(hasCredential ? L("已存入钥匙串") : L("无密钥")).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            HStack(spacing: 8) { actions() }
        }
        .padding(14)
        .nativeControlSurface()
    }
}

// MARK: - Storage usage
public struct StorageSegment: Identifiable {
    public let id: String
    public let title: String
    public let byteCount: Int64
    public let color: Color

    public init(id: String? = nil, title: String, byteCount: Int64, color: Color) {
        self.id = id ?? title; self.title = title; self.byteCount = byteCount; self.color = color
    }
}

public struct StorageBreakdownBar<Trailing: View>: View {
    public typealias Segment = StorageSegment
    public let totalDiskBytes: Int64
    public let segments: [StorageSegment]
    private let trailing: Trailing

    public init(totalDiskBytes: Int64, segments: [StorageSegment], @ViewBuilder trailing: () -> Trailing) {
        self.totalDiskBytes = totalDiskBytes; self.segments = segments; self.trailing = trailing()
    }

    public init(totalDiskBytes: Int64, segments: [StorageSegment]) where Trailing == EmptyView {
        self.totalDiskBytes = totalDiskBytes; self.segments = segments; self.trailing = EmptyView()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geometry in
                let total = max(Double(totalDiskBytes), 1.0)
                HStack(spacing: 2) {
                    ForEach(segments) { segment in
                        let width = max(Double(segment.byteCount) / total * geometry.size.width, segment.byteCount > 0 ? 4.0 : 0.0)
                        Capsule()
                            .fill(LinearGradient(colors: [segment.color, segment.color.opacity(0.85)], startPoint: .top, endPoint: .bottom))
                            .frame(width: width)
                    }
                    Capsule().fill(Color.secondary.opacity(0.12))
                }
            }
            .frame(height: 8).clipShape(Capsule())

            HStack(alignment: .center, spacing: 16) {
                ForEach(segments) { segment in
                    HStack(spacing: 5) {
                        Circle().fill(segment.color).frame(width: 8, height: 8)
                        Text(segment.title).font(.caption).foregroundStyle(.primary)
                        let mb = Double(segment.byteCount) / 1_000_000.0
                        Text(mb >= 1000 ? String(format: "%.1f GB", mb / 1000.0) : String(format: "%.0f MB", mb))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                trailing
            }
        }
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
