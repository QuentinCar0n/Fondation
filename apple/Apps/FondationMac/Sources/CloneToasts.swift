import AppKit
import FondationKit

/// Clone de projet en arrière-plan avec les toasts T3 (ProjectCloneToasts) :
/// "Cloning <name>" (Cancel) puis "Cloned <name>" (Open project), ou "Failed to clone <name>" /
/// "Cancelled cloning <name>" avec Retry et Remove project.
@MainActor
enum CloneToasts {
    static func displayName(url: String, name: String?) -> String {
        if let name, !name.isEmpty { return name }
        var last = url.split(whereSeparator: { $0 == "/" || $0 == ":" }).last.map(String.init) ?? url
        if last.hasSuffix(".git") { last.removeLast(4) }
        return last
    }

    static func start(store: FondationStoreViewModel, url: String, parent: String, name: String?,
                      onOpen: @escaping (AddedProject) -> Void) {
        let n = displayName(url: url, name: name)
        let dest = (parent as NSString).appendingPathComponent(n)
        var task: Task<Void, Never>?
        let loading = ToastCenter.shared.show(.loading, "Cloning \(n)", description: dest,
                                              action: .init(title: "Cancel") { task?.cancel() }, duration: nil)
        let retry = ToastCenter.Action(title: "Retry") { start(store: store, url: url, parent: parent, name: name, onOpen: onOpen) }
        let remove = ToastCenter.Action(title: "Remove project") {
            // Un clone interrompu peut avoir laissé un projet enregistré sur ce dossier : on le retire (le dossier reste).
            if let p = store.shell?.projects.first(where: { $0.rootPath == dest }) { Task { await store.deleteProject(p.id) } }
        }
        task = Task {
            do {
                let added = try await store.cloneProject(url: url, parent: parent, name: name)
                try Task.checkCancellation()
                ToastCenter.shared.dismiss(loading)
                ToastCenter.shared.show(.success, "Cloned \(n)", description: added.rootPath,
                                        action: .init(title: "Open project") { onOpen(added) }, duration: 8)
            } catch {
                ToastCenter.shared.dismiss(loading)
                if Task.isCancelled || (error as? URLError)?.code == .cancelled || error is CancellationError {
                    ToastCenter.shared.show(.info, "Cancelled cloning \(n)", description: dest, action: retry, secondary: remove, duration: nil)
                } else {
                    let msg = error.localizedDescription
                    ToastCenter.shared.show(.error, "Failed to clone \(n)", description: msg.isEmpty ? "The clone failed." : msg,
                                            action: retry, secondary: remove, duration: nil)
                }
            }
        }
    }
}
