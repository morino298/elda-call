import SwiftUI
import UniformTypeIdentifiers

struct CallView: View {
    @StateObject private var engine = CallEngine()
    @State private var importing = false

    var body: some View {
        VStack(spacing: 16) {
            Text("エルダ通話")
                .font(.title2)
                .bold()
            Text(engine.status)
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if !engine.ready {
                setupCard
            }

            List(engine.lines) { line in
                HStack(alignment: .top, spacing: 8) {
                    Text(line.speaker)
                        .font(.caption)
                        .bold()
                        .foregroundStyle(line.speaker == "エルダ" ? .purple : .secondary)
                    Text(line.text)
                }
            }
            .listStyle(.plain)

            ProgressView(value: Double(engine.level))
                .opacity(engine.listening ? 1 : 0.3)

            Button {
                engine.toggleListening()
            } label: {
                Text(engine.listening ? "聞き取りを止める" : "話す")
                    .font(.title3)
                    .bold()
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(engine.listening ? Color.red : Color.accentColor)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .disabled(!engine.ready)
        }
        .padding()
        .task { await engine.start() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .wav], allowsMultipleSelection: false) { result in
            if let urls = try? result.get(), let url = urls.first {
                engine.importReference(url)
            }
        }
        .alert(
            "お知らせ",
            isPresented: Binding(
                get: { engine.alertText != nil },
                set: { if !$0 { engine.alertText = nil } }
            )
        ) {
            Button("OK") { engine.alertText = nil }
        } message: {
            Text(engine.alertText ?? "")
        }
    }

    private var setupCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("音声モデル")
                Spacer()
                if engine.modelReady {
                    Text("準備完了").foregroundStyle(.secondary)
                } else if engine.downloading {
                    Text("ダウンロード中…").foregroundStyle(.secondary)
                } else {
                    Button("ダウンロード") { engine.downloadModel() }
                }
            }
            HStack {
                Text("参照音声（エルダの声）")
                Spacer()
                if engine.referenceReady {
                    Text("登録済み").foregroundStyle(.secondary)
                } else {
                    Button("ファイルから選ぶ") { importing = true }
                        .disabled(!engine.modelReady)
                }
            }
            HStack {
                Text("聞き取りモデル")
                Spacer()
                Text(engine.haasReady ? "準備完了" : "読み込み中…")
                    .foregroundStyle(.secondary)
            }
            Text("参照音声はアプリに同梱されません。初回だけファイルから選んでください。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
