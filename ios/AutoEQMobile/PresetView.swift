import SwiftUI

struct PresetView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = PresetStore()
    @ObservedObject var player: LocalPlayer
    @State private var name = ""
    @State private var deleting: PresetStore.Preset?

    var body: some View {
        NavigationStack {
            ZStack {
                StudioCanvas()
                List {
                    Section {
                        TextField("例如：书房 · 近场", text: $name)
                            .submitLabel(.done)
                        Button {
                            if store.save(name: name, gains: player.gains) { name = "" }
                        } label: {
                            Label("保存当前十段参数", systemImage: "plus.circle.fill")
                                .foregroundStyle(StudioTheme.accent)
                        }
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } footer: {
                        Text("仅将名称、十段增益和保存时间存到本机，不保存录音、配对码或设备标识。")
                    }
                    .listRowBackground(Color.white.opacity(0.06))

                    if let error = store.errorMessage {
                        Text(error)
                            .foregroundStyle(StudioTheme.amber)
                            .listRowBackground(Color.white.opacity(0.06))
                    }

                    Section {
                        if store.presets.isEmpty {
                            Text("还没有保存的预设").foregroundStyle(.secondary)
                        }
                        ForEach(store.presets) { item in
                            Button {
                                player.loadPreset(item)
                                dismiss()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.name).foregroundStyle(.primary)
                                        Text(item.saved.formatted(date: .abbreviated, time: .shortened))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text("应用")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(StudioTheme.accent)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .background(StudioTheme.accent.opacity(0.14), in: Capsule())
                                }
                                .frame(minHeight: 40)
                                .contentShape(Rectangle())
                            }
                            .disabled(player.output == nil)
                            .swipeActions(allowsFullSwipe: false) {
                                Button(role: .destructive) { deleting = item } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    } header: {
                        Text("已保存 · \(store.presets.count) / 24")
                    } footer: {
                        Text("点按预设会替换当前调音和复测结果，应用到\(player.output?.name ?? "当前输出")。左滑可删除。")
                    }
                    .listRowBackground(Color.white.opacity(0.06))
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("预设库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .alert("删除预设？", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { item in
                Button("删除", role: .destructive) { store.delete(id: item.id) }
                Button("取消", role: .cancel) {}
            } message: { item in Text("删除后无法恢复「\(item.name)」。") }
        }
        .preferredColorScheme(.dark)
        .tint(StudioTheme.accent)
    }
}
