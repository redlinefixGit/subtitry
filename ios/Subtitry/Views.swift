import SwiftUI
import WebKit

private let paper = Color(red: 1, green: 0.992, blue: 0.969)
private let ink = Color(red: 0.067, green: 0.067, blue: 0.067)
private let soft = Color(red: 0.953, green: 0.937, blue: 0.890)
private let accent = Color(red: 0.094, green: 0.275, blue: 0.82)

struct WebScreen: UIViewRepresentable {
    @EnvironmentObject var model: AppModel

    func makeUIView(context: Context) -> WKWebView {
        model.ensureLoaded()
        return model.webView
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// Пока страница загружается, вместо белого экрана — спокойная заставка.
struct LoadingView: View {
    var body: some View {
        ZStack {
            paper.ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "captions.bubble.fill")
                    .font(.system(size: 54, weight: .semibold))
                    .foregroundStyle(accent)
                Text("Субтитры").font(.title.bold()).foregroundStyle(ink)
                ProgressView().padding(.top, 6)
            }
        }
    }
}

/// Первый запуск: переносим настройки (комната, сервер звонка, распознавание) с компьютера.
struct SetupView: View {
    @EnvironmentObject var model: AppModel
    @State private var code = ""
    @FocusState private var fieldFocused: Bool

    var body: some View {
        ZStack {
            paper.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "captions.bubble.fill")
                            .font(.system(size: 44, weight: .semibold))
                            .foregroundStyle(accent)
                        Text("Субтитры").font(.largeTitle.bold()).foregroundStyle(ink)
                        Text("Чтобы телефон звонил, когда вам звонит дед, перенесите сюда настройки с компьютера.")
                            .font(.title3)
                            .foregroundStyle(ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        step(1, "На компьютере откройте страницу внука и нажмите кнопку настроек справа вверху.")
                        step(2, "Внизу нажмите «Скопировать настройки для iPhone».")
                        step(3, "Здесь нажмите «Вставить». Буфер обмена у Mac и iPhone общий.")
                    }
                    .padding(18)
                    .background(soft, in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                    // Системная кнопка вставки: iOS не спрашивает «Разрешить вставку?», текст приходит сразу.
                    Group {
                        if model.importing {
                            HStack(spacing: 10) { ProgressView().tint(.white); Text("Проверяю настройки…") }
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 58)
                                .background(accent, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        } else {
                            PasteButton(payloadType: String.self) { items in
                                DispatchQueue.main.async {
                                    fieldFocused = false
                                    let text = items.first ?? ""
                                    if text.isEmpty { model.setupError = "Буфер обмена пуст. Скопируйте настройки на компьютере." }
                                    else { code = text; model.importSettings(text) }
                                }
                            }
                            .labelStyle(.titleAndIcon)
                            .font(.title3.weight(.semibold))
                            .tint(accent)
                            .buttonBorderShape(.roundedRectangle(radius: 18))
                            .controlSize(.extraLarge)
                            .frame(maxWidth: .infinity)
                        }
                    }

                    if let error = model.setupError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Или вставьте код вручную").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                        TextField("subs1:…", text: $code, axis: .vertical)
                            .lineLimit(2...4)
                            .font(.callout.monospaced())
                            .padding(12)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(soft, lineWidth: 1.5))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($fieldFocused)
                            .submitLabel(.done)
                            .onSubmit { model.importSettings(code) }
                        if !code.isEmpty && !model.importing {
                            Button("Применить") { fieldFocused = false; model.importSettings(code) }
                                .font(.body.weight(.semibold))
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 32)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)")
                .font(.callout.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .background(accent, in: Circle())
            Text(text).font(.body).foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
        }
    }
}
