import SnatchCore
import SwiftUI

/// ⌘P palette: type to filter, Return to switch, or create a new project with that name.
struct ProjectSwitcher: View {
    @Bindable var model: AppModel
    @State private var query = ""
    @State private var selection = 0
    @FocusState private var focused: Bool

    var matches: [Project] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? model.projects : model.projects.filter { $0.name.lowercased().contains(q) }
    }
    var canCreate: Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return !q.isEmpty && !model.projects.contains { $0.name.caseInsensitiveCompare(q) == .orderedSame }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted)
                TextField("Project", text: $query)
                    .textFieldStyle(.plain).font(Theme.ui(14))
                    .focused($focused)
                    .onSubmit(commit)
                    .onKeyPress(.downArrow) { selection = min(selection + 1, rows - 1); return .handled }
                    .onKeyPress(.upArrow) { selection = max(selection - 1, 0); return .handled }
            }
            .padding(12)
            Theme.line.frame(height: 1)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(Array(matches.enumerated()), id: \.element.id) { i, p in
                        row(selected: i == selection, action: { pick(p) }) {
                            Image(systemName: p.id == model.project?.id ? "checkmark" : "folder").frame(width: 16)
                                .foregroundStyle(p.id == model.project?.id ? Theme.green : Theme.muted)
                            Text(p.name).font(Theme.ui(13, .medium))
                            Spacer()
                            Text(p.lastUsed.map { $0.formatted(.relative(presentation: .numeric)) } ?? "").font(Theme.ui(11)).foregroundStyle(Theme.muted)
                        }
                    }
                    if canCreate {
                        row(selected: selection == matches.count, action: create) {
                            Image(systemName: "plus").frame(width: 16).foregroundStyle(Theme.blue)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("New project “\(query.trimmingCharacters(in: .whitespaces))”").font(Theme.ui(13, .medium))
                                Text("in \((model.library.projectsFolder.path as NSString).abbreviatingWithTildeInPath)")
                                    .font(Theme.ui(10)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                        }
                        row(selected: selection == matches.count + 1, action: createElsewhere) {
                            Image(systemName: "folder.badge.plus").frame(width: 16).foregroundStyle(Theme.blue)
                            Text("New project “\(query.trimmingCharacters(in: .whitespaces))” in…").font(Theme.ui(13, .medium))
                            Spacer()
                        }
                    }
                }
                .padding(6)
            }
            .frame(maxHeight: 320)
        }
        .frame(width: 380)
        .background(Theme.panel)
        .onAppear { focused = true; selection = 0 }
        .onChange(of: query) { selection = 0 }
    }

    var rows: Int { matches.count + (canCreate ? 2 : 0) }

    /// A button: reachable by keyboard and VoiceOver, which also hears which row Return will take.
    func row<C: View>(selected: Bool, action: @escaping () -> Void, @ViewBuilder _ content: () -> C) -> some View {
        Button(action: action) {
            HStack(spacing: 10, content: content)
                .padding(.horizontal, 10).frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Theme.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    func commit() {
        if selection < matches.count { pick(matches[selection]) }
        else if canCreate { selection == matches.count + 1 ? createElsewhere() : create() }
    }
    func pick(_ p: Project) { model.switchProject(p); model.showProjects = false }
    func create() { model.createProject(query.trimmingCharacters(in: .whitespaces)); model.showProjects = false }

    /// Pick the folder the project's folder goes in (a drive, a client folder…).
    func createElsewhere() {
        let name = query.trimmingCharacters(in: .whitespaces)
        model.showProjects = false
        DispatchQueue.main.async {
            if let parent = AppModel.chooseFolder(prompt: "Create “\(name)” Here", from: model.library.projectsFolder) {
                model.createProject(name, in: parent)
            }
        }
    }
}
