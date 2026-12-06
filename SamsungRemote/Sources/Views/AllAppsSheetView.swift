import SwiftUI

struct AllAppsSheetView: View {
    @Bindable var viewModel: RemoteViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredPresets: [TizenApp] {
        guard !trimmedQuery.isEmpty else { return TizenApp.defaults }
        return TizenApp.defaults.filter { preset in
            preset.name.localizedCaseInsensitiveContains(trimmedQuery) ||
            preset.matchKeywords.contains { $0.localizedCaseInsensitiveContains(trimmedQuery) }
        }
    }

    private var filteredInstalledApps: [InstalledTVApp] {
        guard !trimmedQuery.isEmpty else { return viewModel.installedTVApps }
        return viewModel.installedTVApps.filter {
            $0.name.localizedCaseInsensitiveContains(trimmedQuery) ||
            $0.appId.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientBackdropView(status: viewModel.connectionStatus)

                VStack(spacing: 12) {
                    searchBar

                    if filteredPresets.isEmpty && filteredInstalledApps.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        ScrollView(.vertical, showsIndicators: false) {
                            LazyVStack(alignment: .leading, spacing: 18) {
                                if !filteredPresets.isEmpty {
                                    presetsSection
                                }

                                installedSection
                            }
                            .padding(.horizontal, 18)
                            .padding(.bottom, 24)
                        }
                    }
                }
                .padding(.top, 10)
            }
            .navigationTitle("Приложения на ТВ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        viewModel.refreshInstalledApps()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(!viewModel.connectionStatus.isOnline)
                    .accessibilityLabel("Обновить список приложений")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                if viewModel.installedTVApps.isEmpty && viewModel.connectionStatus.isOnline {
                    viewModel.refreshInstalledApps()
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(32)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.white.opacity(0.45))

            TextField("MediaStation X, IPTV Portal, YouTube…", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .foregroundStyle(.white)

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.45))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .liquidGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), tint: Color.white.opacity(0.07))
        .padding(.horizontal, 18)
    }

    private var presetsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Быстрый запуск")

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ],
                spacing: 10
            ) {
                ForEach(filteredPresets) { preset in
                    presetTile(preset)
                }
            }
        }
    }

    private var installedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("Установленные на ТВ")
                Spacer()
                if !viewModel.installedTVApps.isEmpty {
                    Text("\(filteredInstalledApps.count)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.45))
                }
            }

            if viewModel.installedTVApps.isEmpty {
                installedEmptyHint
            } else {
                LazyVStack(spacing: 10) {
                    ForEach(filteredInstalledApps) { app in
                        appRow(app)
                    }
                }
            }
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .bold, design: .rounded))
            .textCase(.uppercase)
            .tracking(0.8)
            .foregroundStyle(.white.opacity(0.5))
            .padding(.leading, 4)
    }

    private func presetTile(_ preset: TizenApp) -> some View {
        let isLaunching = viewModel.launchingAppID == preset.id

        return Button {
            viewModel.launchApp(preset)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    preset.accentColor.opacity(0.45),
                                    preset.accentColor.opacity(0.18)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 34, height: 34)
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .strokeBorder(preset.accentColor.opacity(0.45), lineWidth: 0.7)
                        }

                    if isLaunching {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    } else {
                        Image(systemName: preset.systemImage)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }

                Text(preset.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 52)
        }
        .buttonStyle(
            LiquidGlassButtonStyle(
                shape: RoundedRectangle(cornerRadius: 16, style: .continuous),
                tint: preset.accentColor.opacity(0.11),
                pressedTint: preset.accentColor.opacity(0.28)
            )
        )
        .accessibilityLabel("Запустить \(preset.name)")
    }

    private func appRow(_ app: InstalledTVApp) -> some View {
        let isLaunching = viewModel.launchingAppID == app.id

        return Button {
            viewModel.launchInstalledApp(app)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(GlassPalette.accentCyan.opacity(0.18))
                        .frame(width: 40, height: 40)
                    if isLaunching {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Text(String(app.name.prefix(2)).uppercased())
                            .font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(GlassPalette.accentCyan)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(app.appId)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.45))
                        .lineLimit(1)
                }

                Spacer()

                if app.isRunning {
                    Text("Активно")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(GlassPalette.onlineGreen)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(GlassPalette.onlineGreen.opacity(0.16)))
                } else {
                    Image(systemName: "play.fill")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .padding(12)
        }
        .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 18, style: .continuous)))
    }

    private var installedEmptyHint: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.grid.2x2")
                .font(.title3)
                .foregroundStyle(.white.opacity(0.45))

            VStack(alignment: .leading, spacing: 3) {
                Text(
                    viewModel.connectionStatus.isOnline
                        ? "Полный список программ с ТВ не получен"
                        : "Подключитесь к ТВ для загрузки списка"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.8))

                Text("Кнопки «Быстрый запуск» выше работают сразу без загрузки списка.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.52))
            }

            Spacer(minLength: 0)

            if viewModel.connectionStatus.isOnline {
                Button("Обновить") {
                    viewModel.refreshInstalledApps()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(GlassPalette.accentCyan)
            }
        }
        .padding(14)
        .liquidGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), tint: Color.white.opacity(0.05), shadowRadius: 8)
    }
}
