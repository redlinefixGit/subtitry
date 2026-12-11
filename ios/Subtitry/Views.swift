import SwiftUI
import WebKit

struct WebScreen: UIViewRepresentable {
    @EnvironmentObject var model: AppModel

    func makeUIView(context: Context) -> WKWebView {
        model.ensureLoaded()
        return model.webView
    }

    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// Первый запуск: переносим настройки (комната, сервер звонка, распознавание) с компьютера.
struct SetupView: View {
    @EnvironmentObject var model: AppModel
    @State private var code = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Субтитры").font(.largeTitle.bold())
                Text("Чтобы телефон звонил, когда вам звонит дед, перенесите сюда настройки с компьютера.")
                    .font(.title3)
                VStack(alignment: .leading, spacing: 10) {
                    Label("На компьютере откройте страницу для внука.", systemImage: "1.circle.fill")
                    Label("Нажмите «Настройки для приложения на iPhone» — они скопируются.", systemImage: "2.circle.fill")
                    Label("Здесь нажмите «Вставить». Буфер обмена у Mac и iPhone общий.", systemImage: "3.circle.fill")
                }
                .font(.body)

                Button {
                    if let text = UIPasteboard.general.string { code = text; model.importSettings(text) }
                    else { model.setupError = "Буфер обмена пуст. Скопируйте настройки на компьютере." }
                } label: {
                    Label("Вставить настройки", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.importing)

                TextField("или вставьте вручную: subs1:…", text: $code, axis: .vertical)
                    .lineLimit(2...4)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { model.importSettings(code) }
                if !code.isEmpty {
                    Button("Применить") { model.importSettings(code) }.disabled(model.importing)
                }

                if model.importing { ProgressView("Проверяю настройки…") }
                if let error = model.setupError {
                    Text(error).foregroundStyle(.red)
                }
            }
            .padding(24)
        }
        // Страница грузится в невидимом окне и сохраняет настройки у себя.
        .background(HiddenWeb().frame(width: 1, height: 1).opacity(0.01))
    }
}

private struct HiddenWeb: UIViewRepresentable {
    @EnvironmentObject var model: AppModel
    func makeUIView(context: Context) -> WKWebView { model.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
