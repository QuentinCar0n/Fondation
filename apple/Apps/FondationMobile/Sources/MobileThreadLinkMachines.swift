import FondationKit
import SwiftUI

// [ios-threads] Machines de la feuille T3 "Link a machine" : les pairs liés du démon ("Linked"), puis les
// environnements enregistrés dans l'app qui ne sont ni le démon courant ni liés ("Not connected").
@MainActor
func mobileTimelineMachines(_ store: FondationStoreViewModel) -> [TimelineMachine] {
    var list = store.peers.map { TimelineMachine(id: $0.environmentId, label: $0.name, linked: true) }
    let current = store.baseURL.absoluteString
    var seen = Set(list.map(\.label))
    if let own = store.shell?.environment.name { seen.insert(own) }
    for env in MobileEnvironmentStore.shared.saved where env.url != current && !seen.contains(env.label) {
        seen.insert(env.label)
        list.append(TimelineMachine(id: "saved:\(env.id)", label: env.label, linked: false))
    }
    return list
}
