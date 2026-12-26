//
//  TeamEditorView.swift
//  March7thiOS
//
//  Editor for one official challenge team. Android ships the same screen
//  (ui/TeamEditor.kt): four ordered slots, one technique option per slot, and a
//  roster that comes from the pinned core instead of a hand-written list. The
//  settings shape is [[characterKey, technique], …], which is exactly what the
//  Python validator expects, so nothing is translated on the way out.
//

import SwiftUI

struct TeamEditorView: View {
    @Environment(\.m7Palette) private var theme
    @ObservedObject var coordinator: TaskCoordinator
    /// Settings key, for example "forgottenhall_team1".
    let teamKey: String
    let title: String

    @Environment(\.dismiss) private var dismiss
    @State private var pickerSlot: Int?
    @State private var showingPicker = false

    private var members: [TeamMember] { coordinator.team(teamKey) }

    var body: some View {
        NavigationView {
            List {
                Section {
                    ForEach(Array(members.enumerated()), id: \.offset) { index, member in
                        row(index: index, member: member)
                    }
                    if members.count < TeamMember.maximumCount {
                        Button {
                            pickerSlot = members.count
                            showingPicker = true
                        } label: {
                            Label("添加第 \(members.count + 1) 位", systemImage: "plus.circle")
                        }
                    }
                } header: {
                    Text("出场顺序")
                } footer: {
                    Text("秘技 -1 表示最后放秘技并普攻，0 表示不放秘技。至少保留一名角色，且不能重复。")
                }
            }
            .navigationViewStyle(.stack)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showingPicker) {
                CharacterPickerView(catalog: coordinator.characterCatalog,
                                    excluded: Set(members.map(\.key))) { character in
                    insert(character, at: pickerSlot ?? members.count)
                }
            }
        }
    }

    private func row(index: Int, member: TeamMember) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(index + 1)")
                    .font(.caption.weight(.bold))
                    .frame(width: 20, height: 20)
                    .background(theme.primary.opacity(0.15), in: Circle())
                    .foregroundStyle(theme.primary)
                Text(coordinator.characterCatalog.displayName(member.key))
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    replace(at: index)
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("替换第 \(index + 1) 位")
                Button(role: .destructive) {
                    remove(at: index)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .disabled(members.count <= 1)
                .accessibilityLabel("移除第 \(index + 1) 位")
            }
            Stepper(value: techniqueBinding(index: index), in: TeamMember.techniqueRange) {
                Text(techniqueLabel(member.technique))
                    .font(.caption)
                    .foregroundStyle(theme.onSurfaceVariant)
            }
        }
        .padding(.vertical, 2)
    }

    private func techniqueLabel(_ value: Int) -> String {
        switch value {
        case -1: return "秘技：最后放并普攻"
        case 0: return "秘技：不使用"
        default: return "秘技：\(value) 次"
        }
    }

    private func techniqueBinding(index: Int) -> Binding<Int> {
        Binding(get: {
            members.indices.contains(index) ? members[index].technique : 0
        }, set: { value in
            var current = members
            guard current.indices.contains(index) else { return }
            current[index].technique = value
            coordinator.setTeam(teamKey, current)
        })
    }

    private func insert(_ character: CharacterCatalog.Character, at index: Int) {
        var current = members
        guard current.count < TeamMember.maximumCount,
              !current.contains(where: { $0.key == character.id }) else { return }
        current.insert(TeamMember(key: character.id, technique: 0), at: min(index, current.count))
        coordinator.setTeam(teamKey, current)
    }

    private func replace(at index: Int) {
        pickerSlot = index
        showingPicker = true
    }

    private func remove(at index: Int) {
        var current = members
        guard current.count > 1, current.indices.contains(index) else { return }
        current.remove(at: index)
        coordinator.setTeam(teamKey, current)
    }
}

/// Roster picker. Characters already in the team are hidden rather than shown
/// disabled, because the validator rejects duplicates and an unusable row only
/// invites a failed edit.
struct CharacterPickerView: View {
    @Environment(\.m7Palette) private var theme
    let catalog: CharacterCatalog
    let excluded: Set<String>
    let onPick: (CharacterCatalog.Character) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var visible: [CharacterCatalog.Character] {
        catalog.search(query).filter { !excluded.contains($0.id) }
    }

    var body: some View {
        NavigationView {
            Group {
                if catalog.isEmpty {
                    placeholder("找不到角色清单",
                                detail: "March7thCore 内缺少 assets/config/character_names.json",
                                symbol: "questionmark.circle")
                } else if visible.isEmpty {
                    placeholder("没有匹配的角色", detail: "换一个关键词试试", symbol: "magnifyingglass")
                } else {
                    List(visible) { character in
                        Button {
                            onPick(character)
                            dismiss()
                        } label: {
                            HStack {
                                Text(character.name).foregroundStyle(.primary)
                                Spacer()
                                Text(character.id)
                                    .font(.caption2)
                                    .foregroundStyle(theme.onSurfaceVariant)
                            }
                        }
                    }
                    .listStyle(.plain)
                }
            }
            .searchable(text: $query, prompt: "搜索角色名")
            .navigationViewStyle(.stack)
            .navigationTitle("选择角色")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }

    private func placeholder(_ title: String, detail: String, symbol: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(theme.onSurfaceVariant)
            Text(title).font(.subheadline.weight(.semibold))
            Text(detail)
                .font(.caption)
                .foregroundStyle(theme.onSurfaceVariant)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
