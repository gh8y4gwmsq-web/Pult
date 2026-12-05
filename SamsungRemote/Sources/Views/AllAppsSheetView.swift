import SwiftUI

struct AllAppsSheetView: View {
    @Bindable var viewModel: RemoteViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var query: String = ""

    private var filteredApps: [InstalledTVApp] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return viewModel.installedTVApps }
        return viewModel.installedTVApps.filter {
            $0.name.localizedCaseInsensitiveContains(trimmed) ||
            $0.appId.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientBackdropView(status: viewModel.connectionStatus)

                VStack(spacing: 12) {
                    searchBar

                    if viewModel.installedTVApps.isEmpty {
                        emptyState
                    } else if filteredApps.isEmpty {
                        ContentUnavailableView.search(text: query)
                    } else {
                        ScrollView(.vertical, showsIndicators: false) {
                            LazyVStack(spacing: 10) {
                                ForEach(filteredApps) { app in
                                    appRow(app)
                                }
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

            TextField("Поиск среди приложений ТВ…", text: $query)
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

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.grid.2x2")
                .font(.largeTitle)
                .foregroundStyle(.white.opacity(0.45))
            Text(
                viewModel.connectionStatus.isOnline
                    ? "Запрашиваем список приложений с телевизора…"
                    : "Подключитесь к телевизору, чтобы загрузить установленные приложения."
            )
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.6))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)

            if viewModel.connectionStatus.isOnline {
                Button("Запросить снова") {
                    viewModel.refreshInstalledApps()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(GlassPalette.accentCyan)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
