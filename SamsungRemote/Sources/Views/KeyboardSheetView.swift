import SwiftUI

struct KeyboardSheetView: View {
    @Bindable var viewModel: RemoteViewModel
    @FocusState private var isInputFocused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                AmbientBackdropView(status: viewModel.connectionStatus)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 16) {
                        modePicker
                        textInputCard
                        clipboardActionsRow

                        if viewModel.keyboardMode == .direct {
                            directModeControls
                        } else {
                            commandModeControls
                        }

                        helperNote
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 10)
                    .padding(.bottom, 24)
                }
            }
            .navigationTitle("Клавиатура ТВ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    statusChip
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Готово") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(220))
                    isInputFocused = true
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationCornerRadius(32)
    }

    private var statusChip: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(viewModel.connectionStatus.isOnline ? GlassPalette.onlineGreen : GlassPalette.warningAmber)
                .frame(width: 7, height: 7)
            Text(viewModel.connectionStatus.isOnline ? "Онлайн" : "Офлайн")
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.75))
        }
    }

    private var modePicker: some View {
        Picker("Режим ввода", selection: $viewModel.keyboardMode) {
            ForEach(KeyboardInputMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    private var textInputCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.white.opacity(0.45))

                TextField(
                    viewModel.keyboardMode == .direct
                        ? "Введите текст для ТВ…"
                        : "Печатайте (живая отправка)…",
                    text: $viewModel.keyboardText,
                    axis: .vertical
                )
                .lineLimit(1...3)
                .focused($isInputFocused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(false)
                .submitLabel(.send)
                .foregroundStyle(.white)
                .onSubmit {
                    if viewModel.keyboardMode == .direct {
                        viewModel.sendDirectText(viewModel.keyboardText)
                    } else {
                        viewModel.sendKey(.enter, strongHaptic: true)
                    }
                }
                .onChange(of: viewModel.keyboardText) { _, newValue in
                    if viewModel.keyboardMode == .commands {
                        viewModel.syncLiveText(newValue)
                    }
                }

                if !viewModel.keyboardText.isEmpty {
                    Button {
                        viewModel.clearKeyboardField()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Очистить поле")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .liquidGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous), tint: Color.white.opacity(0.08))
        }
    }

    private var clipboardActionsRow: some View {
        HStack(spacing: 10) {
            Button {
                viewModel.pasteFromClipboard(andSend: false)
            } label: {
                Label("Вставить", systemImage: "doc.on.clipboard")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
            }
            .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))

            Button {
                viewModel.pasteFromClipboard(andSend: true)
            } label: {
                Label("Вставить и отправить", systemImage: "paperplane.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
            }
            .buttonStyle(
                LiquidGlassButtonStyle(
                    shape: RoundedRectangle(cornerRadius: 14, style: .continuous),
                    tint: GlassPalette.accentCyan.opacity(0.22)
                )
            )

            Button {
                viewModel.clearKeyboardField()
            } label: {
                Image(systemName: "trash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 44, height: 42)
            }
            .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))
            .accessibilityLabel("Очистить поле")
        }
    }

    private var directModeControls: some View {
        VStack(spacing: 12) {
            Button {
                viewModel.sendDirectText(viewModel.keyboardText)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title3)
                    Text("Отправить текст на ТВ")
                        .font(.headline)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
            }
            .buttonStyle(
                LiquidGlassButtonStyle(
                    shape: RoundedRectangle(cornerRadius: 18, style: .continuous),
                    tint: GlassPalette.accentCyan.opacity(0.32),
                    pressedTint: GlassPalette.accentCyan.opacity(0.48)
                )
            )
            .disabled(viewModel.keyboardText.isEmpty)
            .opacity(viewModel.keyboardText.isEmpty ? 0.5 : 1.0)

            HStack(spacing: 10) {
                Button {
                    viewModel.sendInputEnd()
                } label: {
                    Label("Завершить ввод", systemImage: "checkmark.rectangle")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))

                Button {
                    viewModel.sendKey(.enter, strongHaptic: true)
                } label: {
                    Label("Enter", systemImage: "return")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 104, height: 42)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))

                Button {
                    viewModel.sendKey(.back)
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 42)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))
                .accessibilityLabel("Назад")
            }

            Toggle(isOn: $viewModel.autoFinishDirectInput) {
                Text("Автоматически отправлять SendInputEnd")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.75))
            }
            .tint(GlassPalette.accentCyan)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .liquidGlass(in: RoundedRectangle(cornerRadius: 14, style: .continuous), tint: Color.white.opacity(0.035), shadowRadius: 6)
        }
    }

    private var commandModeControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                keyButton("chevron.left", label: "Влево") { viewModel.sendKey(.left) }
                keyButton("chevron.up", label: "Вверх") { viewModel.sendKey(.up) }
                keyButton("chevron.down", label: "Вниз") { viewModel.sendKey(.down) }
                keyButton("chevron.right", label: "Вправо") { viewModel.sendKey(.right) }
            }

            HStack(spacing: 10) {
                Button {
                    if !viewModel.keyboardText.isEmpty {
                        viewModel.keyboardText.removeLast()
                    } else {
                        viewModel.sendKey(.back)
                    }
                } label: {
                    Label("Стереть", systemImage: "delete.left")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))

                Button {
                    viewModel.keyboardText.append(" ")
                } label: {
                    Text("Пробел")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))

                Button {
                    viewModel.sendKey(.back)
                } label: {
                    Label("Назад", systemImage: "arrow.uturn.backward")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)))
            }

            HStack(spacing: 10) {
                Button {
                    viewModel.sendInputEnd()
                } label: {
                    Label("SendInputEnd", systemImage: "keyboard.chevron.compact.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                }
                .buttonStyle(LiquidGlassButtonStyle(shape: RoundedRectangle(cornerRadius: 15, style: .continuous)))

                Button {
                    viewModel.sendKey(.enter, strongHaptic: true)
                } label: {
                    Label("OK / Enter", systemImage: "return")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                }
                .buttonStyle(
                    LiquidGlassButtonStyle(
                        shape: RoundedRectangle(cornerRadius: 15, style: .continuous),
                        tint: GlassPalette.accentCyan.opacity(0.30)
                    )
                )
            }
        }
    }

    private func keyButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        RepeatableGlassControl(
            shape: RoundedRectangle(cornerRadius: 14, style: .continuous),
            accessibilityLabel: label,
            action: action
        ) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
        }
    }

    private var helperNote: some View {
        Text(
            viewModel.activeDevice?.brand.supportsDirectKeyboard == false
                ? "Для этого типа ТВ используйте режим «Клавиши» (стрелки, OK и Назад) для ввода на экранной клавиатуре."
                : "Перед отправкой текста откройте поле поиска или экранную клавиатуру на телевизоре. Для приложений со своей клавиатурой используйте режим «Клавиши»."
        )
        .font(.caption2)
        .foregroundStyle(.white.opacity(0.45))
        .multilineTextAlignment(.center)
        .padding(.horizontal, 8)
        .padding(.top, 2)
    }
}
