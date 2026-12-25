import FondationKit
import os
import SwiftUI
import UIKit

/// Fil du thread en UIKit (perf, ios/perf.md section 10).
///
/// - Chaque ligne a une vue SwiftUI persistante par id (`UIHostingConfiguration.makeContentView()`, sans
///   contrôleur enfant) : une ligne qui revient à l'écran n'est ni recréée ni re-mesurée, son état
///   (@State, pli "Worked for") survit.
/// - Pile verticale maison dans une UIScrollView : hauteurs en cache par id et largeur, aucun
///   auto-dimensionnement, aucune cellule recyclée. Les vues sont montées un écran et demi avant d'être
///   visibles et démontées seulement au-delà de six écrans (hystérésis) : un aller-retour ne fait entrer
///   ni sortir aucune vue de la fenêtre.
/// - Hauteurs mesurées une fois, puis tenues à jour par la ligne elle-même (onGeometryChange) : pli
///   ouvert, image chargée, texte en flux. Une ligne au-dessus de l'écran qui change de hauteur décale le
///   contenu d'autant (ancre), rien ne saute.
/// - Préchauffage pendant les temps morts : vues et hauteurs des lignes hors écran préparées par tranches
///   de quelques millisecondes quand la liste ne défile pas.
/// - Mise à jour : seules les lignes dont la donnée a changé (jeton Equatable) reçoivent une nouvelle vue.
///
/// Chemin par défaut. `-FONDATION_TIMELINE swiftui` (argument de lancement ou variable d'environnement)
/// revient au fil SwiftUI (ScrollView + LazyVStack).
enum MobileTimelineMode {
    static let uikit: Bool = {
        let v = UserDefaults.standard.string(forKey: "FONDATION_TIMELINE")
            ?? ProcessInfo.processInfo.environment["FONDATION_TIMELINE"]
        return v != "swiftui"
    }()
}

/// Donnée affichée par une ligne : tant qu'elle est égale, la ligne garde sa vue.
struct MobileTimelineToken: Equatable {
    var items: [TurnItem] = []
    var outputs: [String?] = []
    var running = false
    var durationMs: Int64 = 0
    /// [chat-ui] Dernière réponse du fil (barre d'actions visible).
    var latest = false
    /// The line under a message of the person (#11): its turn runs, the agent has not read it yet.
    var live = false
    var unread = false

    /// Row of a message of the person. Its actions follow the turn, so it changes when one starts or ends.
    static func message(_ item: TurnItem, context: TimelineContext, workingRunId: String?) -> MobileTimelineToken {
        MobileTimelineToken(items: [item], running: context.running, live: item.runId == workingRunId,
                            unread: context.unreadSteerIds.contains(item.id))
    }
}

/// Une ligne du fil. Deux sortes :
/// - ligne de bloc (`block >= 0`) : un simple index, la vue et le jeton viennent des fonctions partagées de
///   `MobileTimelineRows`. Aucune fermeture par ligne : un fil de 3 000 tours a environ 9 000 lignes, et une
///   fermeture par ligne copiait la vue parente à chaque mise à jour (environ 50 MB, perf.md section 11) ;
/// - ligne fixe (en-tête, pied, trou) : peu nombreuses, vue renouvelée à chaque mise à jour.
struct MobileTimelineRowSpec {
    let id: String
    let block: Int
    let fixed: (() -> AnyView)?
    /// How far the view of the row reaches up into the empty space above it. A touch there goes to the row; the row
    /// takes no more room. At most the space between two rows (`ReadingMetrics.timelineGap`), and for the live line the
    /// place of the action bar above it too, while that bar is not shown.
    let lead: CGFloat
    init(id: String, lead: CGFloat = 0, content: @escaping @autoclosure () -> AnyView) {
        self.id = id
        self.block = -1
        self.fixed = content
        self.lead = lead
    }
    private init(blockId: String, index: Int, lead: CGFloat) {
        self.id = blockId
        self.block = index
        self.fixed = nil
        self.lead = lead
    }
    static func block(_ id: String, index: Int, lead: CGFloat = 0) -> MobileTimelineRowSpec { .init(blockId: id, index: index, lead: lead) }
}

/// Lignes du fil et fonctions partagées qui construisent la vue et le jeton d'une ligne de bloc.
struct MobileTimelineRows {
    var rows: [MobileTimelineRowSpec]
    var content: (Int) -> AnyView = { _ in AnyView(EmptyView()) }
    var token: (Int) -> MobileTimelineToken = { _ in MobileTimelineToken() }
    /// Premier élément d'une ligne de bloc et son ordinal (position de lecture enregistrée, ThreadScrollPosition).
    var firstItem: (Int) -> (id: String?, ordinal: UInt64?) = { _ in (nil, nil) }
}

/// Position de lecture rapportée par le fil : ligne en haut de l'écran et décalage depuis son haut.
struct MobileTimelinePosition {
    let rowId: String
    let itemId: String?
    let ordinal: UInt64?
    let offset: CGFloat
    let atEnd: Bool
}

private let timelineSignposter = OSSignposter(subsystem: "com.ultra.fondation.mobile", category: "timeline")

struct MobileTimelineCollection: UIViewRepresentable {
    let model: MobileTimelineRows
    /// Incrémenté par "Scroll to end" : défile jusqu'à la dernière ligne.
    let scrollToEndToken: Int
    /// Ligne suivie (lecture à voix haute) : `focusRequest` incrémenté fait défiler jusqu'à elle, même hors de
    /// la fenêtre de vues montées. `onFocusAway` dit si elle est sortie de l'écran.
    var focusId: String? = nil
    var focusRequest: Int = 0
    var onFocusAway: (Bool) -> Void = { _ in }
    /// [w4] Réglages > Chat > « Open threads at your last message » : fil ouvert et ligne du dernier message
    /// de l'utilisateur, posée en haut de l'écran une fois par ouverture.
    var openThreadId: String? = nil
    var openAnchorId: String? = nil
    /// Restauration après un crash ou une éviction (ThreadScrollRestore) : ligne remise en haut de l'écran,
    /// `restoreOffset` points sous son haut, une fois par fil. `onRestored` : posée (ou abandonnée, geste avant).
    var restoreThreadId: String? = nil
    var restoreRowId: String? = nil
    var restoreOffset: CGFloat = 0
    var onRestored: () -> Void = {}
    /// Position de lecture à chaque changement (le receveur regroupe les écritures).
    var onPosition: ((MobileTimelinePosition) -> Void)? = nil
    let onFarFromEnd: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MobileTimelineScrollView {
        let sv = MobileTimelineScrollView()
        sv.backgroundColor = .clear
        sv.keyboardDismissMode = .interactive
        sv.alwaysBounceVertical = true
        sv.showsHorizontalScrollIndicator = false
        sv.delegate = context.coordinator
        context.coordinator.attach(sv)
        context.coordinator.lastFocusRequest = focusRequest
        return sv
    }

    func updateUIView(_ sv: MobileTimelineScrollView, context: Context) {
        let c = context.coordinator
        c.onFarFromEnd = onFarFromEnd
        c.setBottomInset(context.environment.mobileFloatingBottomInset, // [chat-ui] composer flottant
                         animated: context.transaction.animation != nil && !context.environment.accessibilityReduceMotion)
        c.setOpenAnchor(thread: openThreadId, id: openAnchorId) // [w4]
        c.setRestore(thread: restoreThreadId, row: restoreRowId, offset: restoreOffset)
        c.onRestored = onRestored
        c.onPosition = onPosition
        c.apply(model)
        if scrollToEndToken != c.lastScrollToken {
            c.lastScrollToken = scrollToEndToken
            c.scrollToEnd(animated: !context.environment.accessibilityReduceMotion)
        }
        c.onFocusAway = onFocusAway
        if c.focusId != focusId {
            c.focusId = focusId
            c.checkFocus()
        }
        if focusRequest != c.lastFocusRequest {
            c.lastFocusRequest = focusRequest
            if let focusId { c.scrollTo(id: focusId, animated: !context.environment.accessibilityReduceMotion) }
        }
    }

    static func dismantleUIView(_ sv: MobileTimelineScrollView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: NSObject, UIScrollViewDelegate {
        private weak var scroll: MobileTimelineScrollView?
        private(set) var ids: [String] = []
        private var index: [String: Int] = [:]
        private var specs: [String: MobileTimelineRowSpec] = [:]
        private var hosts: [String: MobileTimelineHost] = [:]
        private var mounted: Set<String> = []
        private let heights = MobileTimelineHeights()
        private var ys: [CGFloat] = []
        private var hs: [CGFloat] = []
        private var total: CGFloat = 0
        var lastScrollToken = 0
        var onFarFromEnd: (Bool) -> Void = { _ in }
        var focusId: String?
        var lastFocusRequest = 0
        var onFocusAway: (Bool) -> Void = { _ in }
        private var focusAway = false
        private var scrollTarget: String?
        private var far = false
        private var pendingEnd = true
        private var adjusting = false
        /// [w4] Ancre d'ouverture (dernier message de l'utilisateur), appliquée une fois par fil ouvert.
        private var openThread: String?
        private var openAnchor: String?
        private var openAnchorDone = false
        /// Row placed at the top by the open anchor or a restore, held there until the user scrolls:
        /// rows above or below it that resize later (an image going from its 4:3 placeholder to its real
        /// ratio on a slow link) move the offset with it. Without this, a short tail under the anchor
        /// counted as "at the end", and growing images below dragged the view down by a screen.
        private var heldAnchor: (id: String, offset: CGFloat?)?

        func setOpenAnchor(thread: String?, id: String?) {
            if thread != openThread {
                openThread = thread
                openAnchorDone = false
                heldAnchor = nil
            } else if let openAnchor, openAnchor != id, heldAnchor?.id == openAnchor {
                // The question was answered. Stop pinning the now shorter answer
                // history above the next reply.
                heldAnchor = nil
            }
            openAnchor = id
        }

        /// Pose l'ancre en haut de l'écran dès que sa ligne existe ; sans ancre, rien ne change (fin du fil).
        private func applyOpenAnchor() {
            if applyRestore() { return }
            guard !openAnchorDone, !userDragged, let id = openAnchor, index[id] != nil else { return }
            openAnchorDone = true
            DispatchQueue.main.async { [weak self] in
                guard let self, !userDragged, openAnchor == id else { return }
                _ = scrollToTop(id: id)
            }
        }

        /// Position restaurée (crash, éviction) : prime sur l'ancre d'ouverture. Un geste de l'utilisateur
        /// avant qu'elle soit prête l'annule.
        private var restoreThread: String?
        private var restoreRow: String?
        private var restoreOffset: CGFloat = 0
        private var restoreDone = false
        private var userDragged = false
        var onRestored: () -> Void = {}
        var onPosition: ((MobileTimelinePosition) -> Void)?
        private var lastPosition: (row: String, offset: CGFloat, atEnd: Bool)?

        func setRestore(thread: String?, row: String?, offset: CGFloat) {
            if thread != restoreThread {
                restoreThread = thread
                restoreDone = false
                userDragged = false
                heldAnchor = nil
            }
            restoreRow = row
            restoreOffset = offset
        }

        private func applyRestore() -> Bool {
            guard !restoreDone, let row = restoreRow, index[row] != nil else { return false }
            restoreDone = true
            openAnchorDone = true
            let done = onRestored
            if userDragged { done(); return true }
            let offset = restoreOffset
            DispatchQueue.main.async { [weak self] in
                _ = self?.scrollToTop(id: row, offset: offset)
                done()
            }
            return true
        }

        /// Rapporte la ligne en haut de l'écran quand elle change (au repos en fin de fil : seulement l'arrivée).
        private func reportPosition(_ sv: UIScrollView) {
            guard let onPosition, !pendingEnd, sv.bounds.width > 0, !ids.isEmpty, ys.count == ids.count else { return }
            let atEnd = distanceToEnd(sv) < 2
            if atEnd, lastPosition?.atEnd == true { return }
            let topY = sv.contentOffset.y + sv.adjustedContentInset.top
            guard let i = anchorIndex(topY: topY) else { return }
            let off = (topY - ys[i]).rounded()
            if let l = lastPosition, l.row == ids[i], l.atEnd == atEnd, abs(l.offset - off) < 1 { return }
            lastPosition = (ids[i], off, atEnd)
            // Ligne fixe en haut (chargement, en-tête d'un fil vide) : rien à retrouver, sauf la fin du fil.
            guard atEnd || specs[ids[i]]?.fixed == nil else { return }
            let first = specs[ids[i]].flatMap { $0.fixed == nil ? blockFirstItem($0.block) : nil }
            onPosition(MobileTimelinePosition(rowId: ids[i], itemId: first?.id, ordinal: first?.ordinal, offset: off, atEnd: atEnd))
        }

        /// Défile pour que la ligne commence en haut de l'écran, sa suite (la réponse) dessous. `offset` :
        /// points sous le haut de la ligne (restauration) ; sinon un petit retrait au-dessus d'elle.
        @discardableResult
        func scrollToTop(id: String, offset: CGFloat? = nil) -> Bool {
            guard let sv = scroll, sv.bounds.width > 0, let i = index[id], i < ys.count else { return false }
            batch {
                for k in max(0, i - 3)...min(ids.count - 1, i + 6) { measure(ids[k]) }
            }
            adjusting = true
            heldAnchor = (id, offset)
            sv.contentOffset.y = heldOffset(sv) ?? sv.contentOffset.y
            adjusting = false
            updateMounted()
            return true
        }

        /// Offset that puts the held row at its place under the top of the screen, within the content.
        private func heldOffset(_ sv: UIScrollView) -> CGFloat? {
            guard let a = heldAnchor, let i = index[a.id], i < ys.count else { return nil }
            // Nothing above the first message (the header row is empty, 1 pt): the chat rests at its top. Held
            // 8 pt under the bar, it went up and came back down with the reply (#26).
            if a.offset == nil, ys[i] <= top + 2 { return -sv.adjustedContentInset.top }
            return min(max(-sv.adjustedContentInset.top, ys[i] - sv.adjustedContentInset.top + (a.offset ?? -8)), endOffset(sv))
        }

        /// Puts the held row back in place after a change of heights or insets. False when no row is held.
        private func keepHeldAnchor(_ sv: UIScrollView) -> Bool {
            guard heldAnchor != nil else { return false }
            guard !sv.isTracking, !sv.isDecelerating else { return true }
            if let y = heldOffset(sv), abs(sv.contentOffset.y - y) > 0.25 { sv.contentOffset.y = y }
            return true
        }
        private var prewarmScheduled = false
        private var lastWidth: CGFloat = 0
        private var lastHeight: CGFloat = 0
        private var lastTopInset: CGFloat?
        /// [chat-ui] Collé à la fin au dernier défilement (avant un changement de hauteur du cadre).
        private var stuckToEnd = true

        /// [chat-ui] Retrait bas = hauteur du composer flottant et de ce qui l'accompagne : la dernière ligne
        /// reste au-dessus, le fil défile dessous. Collé à la fin, on y reste quand le composer grandit.
        /// `animated` : il grandit pour ses pièces jointes, le fil suit le même ressort (`MobileMotion.spring`, #25).
        private var floatingInset: CGFloat = 0
        func setBottomInset(_ raw: CGFloat, animated: Bool = false) {
            floatingInset = raw
            guard let sv = scroll else { return }
            // The feed now runs under the home indicator (ignoresSafeArea) while the stack sits above it: the
            // safe area UIKit adds is the gap below the stack, so the measured stack height is the whole inset.
            let v = max(0, raw)
            guard abs(sv.contentInset.bottom - v) > 0.5 else { return }
            let atEnd = pendingEnd || distanceToEnd(sv) < 2
            let was = adjusting
            adjusting = true
            let change = { [self] in
                sv.contentInset.bottom = v
                sv.verticalScrollIndicatorInsets.bottom = v
                if !pendingEnd, !keepHeldAnchor(sv), atEnd, !sv.isTracking, !sv.isDecelerating { sv.contentOffset.y = endOffset(sv) }
            }
            // Additive (no beginFromCurrentState): a reply that streams meanwhile moves the end, not this curve.
            if animated, !pendingEnd { UIView.animate(springDuration: 0.3, bounce: 0.12, options: .allowUserInteraction, animations: change) } else { change() }
            adjusting = was
            if !pendingEnd { updateMounted() }
        }

        static let estimate: CGFloat = 120
        let spacing: CGFloat = ReadingMetrics.timelineGap
        let top: CGFloat = 24
        let bottom: CGFloat = 12
        /// Fenêtre de vues : au plus `maxHosts` vues de ligne vivantes (montées autour de l'écran, plus celles
        /// gardées pour une mesure récente). Au-delà, les plus loin de l'écran sont libérées ou recyclées.
        private let maxHosts = 160
        private let maxPool = 24
        private var pool: [UIView & UIContentView] = []
        /// Moyenne des hauteurs mesurées : estimation des lignes jamais mesurées (loin dans l'historique).
        private var measuredSum: CGFloat = 0
        private var measuredCount: CGFloat = 0
        private var lastScrollTime: CFTimeInterval = 0

        func attach(_ sv: MobileTimelineScrollView) {
            scroll = sv
            sv.onLayout = { [weak self] in self?.scrollWillLayout() }
        }

        private var width: CGFloat { scroll?.bounds.width ?? 0 }

        // MARK: Données

        private var openRecorded = false
        private var applyMaxMs: Double = 0

        private var blockContent: (Int) -> AnyView = { _ in AnyView(EmptyView()) }
        private var blockToken: (Int) -> MobileTimelineToken = { _ in MobileTimelineToken() }
        private var blockFirstItem: (Int) -> (id: String?, ordinal: UInt64?) = { _ in (nil, nil) }

        private func content(_ spec: MobileTimelineRowSpec?) -> AnyView {
            guard let spec else { return AnyView(EmptyView()) }
            return spec.fixed?() ?? blockContent(spec.block)
        }

        private func token(_ spec: MobileTimelineRowSpec?) -> MobileTimelineToken? {
            guard let spec, spec.fixed == nil else { return nil }
            return blockToken(spec.block)
        }

        func apply(_ model: MobileTimelineRows) {
            guard let sv = scroll else { return }
            let rows = model.rows
            let preAnchor = currentAnchor()
            blockContent = model.content
            blockToken = model.token
            blockFirstItem = model.firstItem
            let t0 = MobileTimelineMetrics.enabled ? CACurrentMediaTime() : 0
            defer {
                if MobileTimelineMetrics.enabled {
                    applyMaxMs = max(applyMaxMs, (CACurrentMediaTime() - t0) * 1000)
                    MobileTimelineMetrics.set("apply_max_ms", (applyMaxMs * 10).rounded() / 10)
                }
            }
            var map: [String: MobileTimelineRowSpec] = [:]
            map.reserveCapacity(rows.count)
            var newIds: [String] = []
            newIds.reserveCapacity(rows.count)
            for r in rows where map[r.id] == nil {
                map[r.id] = r
                newIds.append(r.id)
            }
            // The live line leaves the place of the action bar: its view must not take the touches of the buttons.
            var changed = specs[Self.liveRowId].map { $0.lead != map[Self.liveRowId]?.lead } ?? false
            specs = map
            // Seules les lignes dont la donnée a changé reçoivent une nouvelle vue.
            for (id, host) in hosts {
                guard let spec = map[id] else { continue }
                let token = token(spec)
                if token == nil || token != host.token {
                    host.token = token
                    host.view.configuration = configuration(id: id, content: content(spec))
                    if !mounted.contains(id) {
                        // Hors fenêtre : la hauteur sera re-mesurée avant affichage.
                        heights.forget([id])
                        changed = true
                    }
                }
            }
            let first = ids.isEmpty
            // Nouveaux messages en fin de fil (dernière ligne de contenu changée) : on reste collé en bas si on y
            // était. Historique plus ancien ajouté en tête : rien ne bouge, relayout() garde la ligne visible en place.
            let appended = newIds.count > ids.count && lastContentId(newIds) != lastContentId(ids)
            let wasAtEnd = pendingEnd || distanceToEnd(sv) < 2
            if newIds != ids {
                let gone = Set(ids).subtracting(newIds)
                for id in gone { dropHost(id) }
                heights.forget(Array(gone))
                ids = newIds
                index = Dictionary(uniqueKeysWithValues: newIds.enumerated().map { ($1, $0) })
                changed = true
                // A text that joins takes the place of the live line. The line says its new height a frame later: until
                // then the rows were too high by it (#23).
                if mounted.contains(Self.liveRowId), !pendingEnd {
                    heights.forget([Self.liveRowId])
                    measure(Self.liveRowId)
                }
            }
            if changed && sv.bounds.width > 0 && !pendingEnd {
                relayout(anchor: .some(preAnchor))
                measureBeforeDraw = true
                sv.setNeedsLayout()
            }
            // Nouveaux éléments (ou premier affichage) : rester collé à la fin, comme le fil SwiftUI.
            if first || (appended && wasAtEnd) {
                if sv.bounds.width > 0 && !pendingEnd {
                    DispatchQueue.main.async { [weak self] in self?.scrollToEnd(animated: false) }
                } else {
                    pendingEnd = true
                    sv.setNeedsLayout()
                }
            }
            if !pendingEnd && sv.bounds.width > 0 { applyOpenAnchor() } // [w4] après le défilement de fin
        }

        /// Dernière ligne de contenu (les lignes de pied fixes sont ignorées).
        private func lastContentId(_ list: [String]) -> String? {
            list.last { !Self.footerIds.contains($0) }
        }
        static let liveRowId = "b2-thinking"
        static let footerIds: Set<String> = ["compacting", "settled", "background", "lifecycle"]

        private func configuration(id: String, content: AnyView) -> UIHostingConfiguration<MobileTimelineHosted, EmptyView> {
            UIHostingConfiguration {
                MobileTimelineHosted(id: id, content: content, lead: lead(id)) { [weak self] id, h in self?.reported(id: id, height: h) }
            }
            .margins(.all, 0)
        }

        private func host(for id: String) -> MobileTimelineHost {
            if let h = hosts[id] { return h }
            let spec = specs[id]
            let config = configuration(id: id, content: content(spec))
            let v: UIView & UIContentView
            if let reused = pool.popLast() {
                // Recyclage : la vue d'une ligne partie reçoit la nouvelle ligne (identité SwiftUI remise à zéro
                // par `.id(id)` dans MobileTimelineHosted, aucun état ne passe d'une ligne à l'autre).
                reused.configuration = config
                reused.isHidden = false
                v = reused
            } else {
                v = config.makeContentView()
                v.backgroundColor = .clear
            }
            let h = MobileTimelineHost(view: v, token: token(spec))
            hosts[id] = h
            if hosts.count > maxHosts { evictHosts() }
            return h
        }

        /// The live line stands over the empty place of the action bar: an answer that joins after it goes under it, or the
        /// answer would take its touches.
        private func add(_ view: UIView, to sv: UIScrollView) {
            if let live = hosts[Self.liveRowId]?.view, live !== view, live.superview === sv {
                sv.insertSubview(view, belowSubview: live)
            } else {
                sv.addSubview(view)
            }
        }

        private func dropHost(_ id: String) {
            guard let h = hosts.removeValue(forKey: id) else { return }
            h.view.removeFromSuperview()
            mounted.remove(id)
            if pool.count < maxPool {
                // Contenu vidé : la vue recyclée ne garde ni images ni texte de l'ancienne ligne.
                h.view.configuration = configuration(id: "", content: AnyView(EmptyView()))
                pool.append(h.view)
            }
        }

        /// Libère les vues des lignes hors fenêtre les plus loin de l'écran (leur hauteur reste en cache).
        private func evictHosts() {
            guard let sv = scroll else { return }
            let center = sv.contentOffset.y + sv.bounds.height / 2
            let victims = hosts.keys.filter { !mounted.contains($0) }
                .sorted { abs(y(of: $0) - center) > abs(y(of: $1) - center) }
                .prefix(max(0, hosts.count - maxHosts * 3 / 4))
            for id in victims { dropHost(id) }
        }

        private func lead(_ id: String) -> CGFloat { specs[id]?.lead ?? 0 }

        /// Where the view of row `i` stands: its place in the list, and its reach above it.
        private func frame(_ i: Int, width: CGFloat) -> CGRect {
            let lead = lead(ids[i])
            return CGRect(x: 0, y: ys[i] - lead, width: width, height: hs[i] + lead)
        }

        private func y(of id: String) -> CGFloat {
            guard let i = index[id], i < ys.count else { return 0 }
            return ys[i]
        }

        func teardown() {
            heightTick.invalidate()
            pendingHeights.removeAll()
            for id in Array(hosts.keys) { dropHost(id) }
            pool.removeAll()
        }

        // MARK: Pile

        private func height(_ id: String) -> CGFloat {
            heights.height(id, width: width) ?? (measuredCount > 0 ? (measuredSum / measuredCount).rounded() : Self.estimate)
        }

        /// Recalcule les positions, la taille du contenu et le cadre des vues montées.
        private func rebuild() {
            guard let sv = scroll else { return }
            let w = sv.bounds.width
            ys.removeAll(keepingCapacity: true)
            hs.removeAll(keepingCapacity: true)
            var y = top
            var lastGap: CGFloat = 0
            for id in ids {
                let h = height(id)
                ys.append(y)
                hs.append(h)
                lastGap = gap(h)
                y += h + lastGap
            }
            total = ids.isEmpty ? top + bottom : y - lastGap + bottom
            fixTotal()
            if abs(sv.contentSize.height - total) > 0.25 || abs(sv.contentSize.width - w) > 0.25 {
                sv.contentSize = CGSize(width: w, height: total)
            }
            for id in mounted {
                guard let i = index[id], let host = hosts[id] else { continue }
                let f = frame(i, width: w)
                if host.view.frame != f { host.view.frame = f }
            }
        }

        /// Premier élément dont le bas dépasse `y`.
        private func firstIndex(maxYAbove y: CGFloat) -> Int {
            var lo = 0, hi = ys.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if ys[mid] + hs[mid] < y { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }

        private func indices(minY: CGFloat, maxY: CGFloat) -> Range<Int> {
            let a = firstIndex(maxYAbove: minY)
            var b = a
            while b < ys.count, ys[b] <= maxY { b += 1 }
            return a..<b
        }

        /// Monte les lignes proches de l'écran, démonte les lointaines (hystérésis).
        private func updateMounted(mountScreens: CGFloat = 1.5) {
            guard let sv = scroll, sv.bounds.width > 0, !ys.isEmpty else { return }
            let b = sv.bounds
            // Démontage par nombre, pas par distance : une vue montée et cachée ne coûte rien au défilement, et
            // la remonter coûte une mise en page SwiftUI. Au-delà de `maxMounted`, les plus loin de l'écran
            // (hors ±1,5 écran) sont démontées ; leur vue reste en cache (`hosts`) jusqu'à `maxHosts`.
            for id in mounted where index[id] == nil {
                hosts[id]?.view.removeFromSuperview()
                mounted.remove(id)
            }
            if mounted.count > Self.maxMounted {
                let center = b.midY
                let near = indices(minY: b.minY - b.height * mountScreens, maxY: b.maxY + b.height * mountScreens)
                let victims = mounted.compactMap { id -> (String, CGFloat)? in
                    guard let i = index[id], !near.contains(i) else { return nil }
                    return (id, abs(ys[i] - center))
                }.sorted { $0.1 > $1.1 }.prefix(mounted.count - Self.maxMounted * 3 / 4)
                for (id, _) in victims {
                    hosts[id]?.view.removeFromSuperview()
                    mounted.remove(id)
                }
            }
            let want = indices(minY: b.minY - b.height * mountScreens, maxY: b.maxY + b.height * mountScreens)
            let w = b.width
            for i in want where !mounted.contains(ids[i]) {
                let id = ids[i]
                let host = host(for: id)
                host.view.frame = frame(i, width: w)
                add(host.view, to: sv)
                mounted.insert(id)
            }
            updateAccessibility()
            if MobileTimelineMetrics.enabled {
                if !openRecorded, ids.count > 2, !mounted.isEmpty {
                    openRecorded = true
                    MobileTimelineMetrics.set("open_ms", Int(MobileTimelineMetrics.sinceLaunchMs()))
                    MobileTimelineMetrics.set("mem_open_mb", MobileTimelineMetrics.footprintMB())
                }
                MobileTimelineMetrics.set("hosts", hosts.count)
                MobileTimelineMetrics.set("mounted", mounted.count)
                MobileTimelineMetrics.set("rows", ids.count)
            }
        }

        /// Seules les lignes proches de l'écran sont visibles : les lignes montées plus loin sont cachées
        /// (`isHidden`). SwiftUI ne met alors plus à jour leur position à chaque image du défilement, et
        /// l'accessibilité (VoiceOver, clients d'automatisation) ne parcourt que ce qui est à l'écran, comme
        /// une collection qui n'expose que ses cellules visibles.
        private func updateAccessibility() {
            guard let sv = scroll else { return }
            let b = sv.bounds.insetBy(dx: 0, dy: -sv.bounds.height * 0.5)
            for id in mounted {
                guard let v = hosts[id]?.view else { continue }
                let hidden = !v.frame.intersects(b)
                if v.isHidden != hidden { v.isHidden = hidden }
            }
        }

        // MARK: Mesure

        /// Mesure une ligne à la largeur courante (une fois par id et largeur).
        @discardableResult
        private func measure(_ id: String) -> Bool {
            let w = width
            guard w > 0, heights.height(id, width: w) == nil else { return false }
            let state = timelineSignposter.beginInterval("measure")
            let host = host(for: id)
            if abs(host.view.bounds.width - w) > 0.5 { host.view.frame.size.width = w }
            let size = host.view.systemLayoutSizeFitting(CGSize(width: w, height: UIView.layoutFittingCompressedSize.height),
                                                         withHorizontalFittingPriority: .required,
                                                         verticalFittingPriority: .fittingSizeLevel)
            timelineSignposter.endInterval("measure", state)
            let h = max(1, ceil(size.height - lead(id)))
            setHeight(id, h)
            measuredSum += h
            measuredCount += 1
            // Ligne mesurée loin de l'écran alors que le cache de vues est presque plein : sa vue n'est pas gardée.
            // Sous le plafond, elle l'est : la reconstruire au passage coûterait une image (accroc).
            if hosts.count > maxHosts * 3 / 4, !mounted.contains(id), let sv = scroll, let i = index[id], i < ys.count,
               abs(ys[i] - sv.contentOffset.y) > sv.bounds.height * 4 {
                dropHost(id)
            }
            return true
        }

        /// Mesure les lignes de l'écran (toutes), puis celles de la marge tant que le budget le permet.
        private func ensureMeasured(margin: CGFloat, budget: CFTimeInterval) {
            guard let sv = scroll, sv.bounds.width > 0 else { return }
            for _ in 0..<4 {
                var did = false
                batch {
                    let b = sv.bounds
                    let visible = indices(minY: b.minY, maxY: b.maxY)
                    for i in visible where measure(ids[i]) { did = true }
                    let start = CACurrentMediaTime()
                    for i in indices(minY: b.minY - margin, maxY: b.maxY + margin) where !visible.contains(i) {
                        if CACurrentMediaTime() - start > budget { break }
                        if measure(ids[i]) { did = true }
                    }
                }
                guard did else { break }
            }
        }

        // MARK: Mise en page incrémentale

        /// Décalage à appliquer au défilement à la fin du lot : somme des changements de hauteur des lignes
        /// entièrement au-dessus de l'écran (le contenu visible ne bouge pas).
        private var pendingOffsetDelta: CGFloat = 0

        /// Nouvelle hauteur d'une ligne : seules les positions qui suivent bougent (additions, aucun accès au
        /// cache par id). Une mesure ne coûte plus un recalcul de tout le fil (9 000 lignes à 3 000 tours).
        /// [chat-ui] Espacement après une ligne : aucun pour une ligne vide (pieds "compacting", "background",
        /// indicateur de réflexion caché…), qui ajoutaient chacune 18 pt de vide sous la dernière réponse.
        /// A row that opens or closes frame by frame (live line, issue #23) brings its space with it.
        private func gap(_ h: CGFloat) -> CGFloat { min(spacing, max(0, h - 1.5) * 2) }

        private func setHeight(_ id: String, _ h: CGFloat) {
            heights.set(id, width: width, height: h)
            guard let sv = scroll, hs.count == ids.count, let i = index[id], i < hs.count else { return }
            let d = (h + gap(h)) - (hs[i] + gap(hs[i]))
            guard abs(d) > 0.25 else { return }
            let topY = sv.contentOffset.y + sv.adjustedContentInset.top
            if ys[i] + hs[i] < topY { pendingOffsetDelta += d }
            // La dernière ligne n'a pas d'espacement après elle (voir rebuild).
            total += i == ys.count - 1 ? h - hs[i] : d
            hs[i] = h
            var k = i + 1
            while k < ys.count { ys[k] += d; k += 1 }
        }

        /// [chat-ui] Fin du contenu = bas de la dernière ligne non vide + marge : les pieds vides (1 pt) en fin
        /// de fil n'ajoutent ni espacement ni hauteur sous la dernière réponse.
        private func fixTotal() {
            guard !ys.isEmpty, ys.count == hs.count else { return }
            var i = ys.count - 1
            while i > 0 && hs[i] <= 1.5 { i -= 1 }
            total = ys[i] + hs[i] + bottom - (i > 0 ? spacing - gap(hs[i]) : 0)
        }

        /// Applique un lot de changements de hauteur : taille du contenu, cadres des vues montées, défilement
        /// (collé à la fin, ou compensé pour les lignes au-dessus de l'écran), fenêtre de vues.
        private func batch(_ body: () -> Void) {
            guard let sv = scroll else { body(); return }
            let atEnd = distanceToEnd(sv) < 2
            pendingOffsetDelta = 0
            let wasAdjusting = adjusting
            adjusting = true
            body()
            fixTotal()
            let w = sv.bounds.width
            if abs(sv.contentSize.height - total) > 0.25 || abs(sv.contentSize.width - w) > 0.25 {
                sv.contentSize = CGSize(width: w, height: total)
            }
            for id in mounted {
                guard let i = index[id], i < ys.count, let host = hosts[id] else { continue }
                let f = frame(i, width: w)
                if host.view.frame != f { host.view.frame = f }
            }
            if !pendingEnd && keepHeldAnchor(sv) {
                // Held row: rows above and below it moved, it did not.
            } else if atEnd && !sv.isTracking && !sv.isDecelerating && !pendingEnd {
                sv.contentOffset.y = endOffset(sv)
            } else if abs(pendingOffsetDelta) > 0.25 {
                sv.contentOffset.y += pendingOffsetDelta
            }
            clampPastEnd(sv)
            pendingOffsetDelta = 0
            if !pendingEnd { updateMounted() }
            adjusting = wasAdjusting
        }

        /// Ligne qui doit rester immobile : la première ligne de contenu visible. Les lignes fixes du haut
        /// (en-tête, "Load earlier activity") restent en tête quand l'historique plus ancien arrive : s'ancrer
        /// sur elles ferait sauter la vue vers les nouvelles lignes.
        private func anchorIndex(topY: CGFloat) -> Int? {
            guard !ys.isEmpty, let sv = scroll else { return nil }
            let first = min(firstIndex(maxYAbove: topY), ys.count - 1)
            var i = first
            while i < ys.count, ys[i] < topY + sv.bounds.height {
                if specs[ids[i]]?.fixed == nil { return i }
                i += 1
            }
            return first
        }

        /// Remise en page synchrone, écran immobile : collé à la fin, ou ancré sur la première ligne visible.
        /// Ancre courante (id et position de la première ligne de contenu visible, collé à la fin ou non), à
        /// relever AVANT de changer `ids` et `specs` : après, les index ne correspondent plus aux positions.
        private func currentAnchor() -> (id: String?, y: CGFloat, atEnd: Bool)? {
            guard let sv = scroll, sv.bounds.width > 0, ys.count == ids.count else { return nil }
            let topY = sv.contentOffset.y + sv.adjustedContentInset.top
            let i = anchorIndex(topY: topY)
            return (i.map { ids[$0] }, i.map { ys[$0] } ?? 0, distanceToEnd(sv) < 2)
        }

        private func relayout(anchor pre: (id: String?, y: CGFloat, atEnd: Bool)?? = nil) {
            guard let sv = scroll else { return }
            let a = pre ?? currentAnchor()
            let atEnd = a?.atEnd ?? (distanceToEnd(sv) < 2)
            let anchorId = a?.id
            let old = a?.y
            let wasAdjusting = adjusting
            adjusting = true
            rebuild()
            if !pendingEnd && keepHeldAnchor(sv) {
                // Held row stays in place.
            } else if atEnd && !sv.isTracking && !sv.isDecelerating {
                sv.contentOffset.y = endOffset(sv)
            } else if let id = anchorId, let old, let i = index[id], i < ys.count {
                let d = ys[i] - old
                if abs(d) > 0.25 { sv.contentOffset.y += d }
            }
            clampPastEnd(sv)
            updateMounted()
            adjusting = wasAdjusting
        }

        /// Hauteur rapportée par la ligne elle-même (pli ouvert, image chargée, texte en flux).
        func reported(id: String, height raw: CGFloat) {
            guard let host = hosts[id], let sv = scroll, mounted.contains(id) else { return }
            let w = host.view.bounds.width
            guard w > 0, abs(w - sv.bounds.width) < 0.5 else { return }
            let h = max(1, ceil(raw))
            if let old = heights.height(id, width: w), abs(old - h) < 0.5 {
                // The last word counts: a height on its way since this frame began is already past. Applied, it stayed
                // for good, as the row says each height once, and the next row was drawn over this one.
                pendingHeights[id] = nil
                return
            }
            guard !pendingEnd else { heights.set(id, width: w, height: h); return }
            if ChatPerfFlags.streamBaseline {
                if adjusting {
                    DispatchQueue.main.async { [weak self] in self?.batch { self?.setHeight(id, h) } }
                } else {
                    batch { setHeight(id, h) }
                }
                return
            }
            // Perf: a streaming reply reports a new height at each chunk. Heights land at the next display
            // frame, all in one batch: one content size, frame and scroll change per frame at most.
            pendingHeights[id] = h
            heightTick.schedule()
        }

        private var pendingHeights: [String: CGFloat] = [:]
        private lazy var heightTick = MobileTimelineFrameTick { [weak self] in self?.flushHeights() }

        private func flushHeights() {
            guard !pendingHeights.isEmpty, let sv = scroll else { return }
            if adjusting { heightTick.schedule(); return }
            let pending = pendingHeights
            pendingHeights.removeAll()
            let w = sv.bounds.width
            if pendingEnd {
                for (id, h) in pending { heights.set(id, width: w, height: h) }
                return
            }
            batch {
                for (id, h) in pending where mounted.contains(id) {
                    guard let host = hosts[id], abs(host.view.bounds.width - w) < 0.5 else { continue }
                    if let old = heights.height(id, width: w), abs(old - h) < 0.5 { continue }
                    setHeight(id, h)
                }
            }
        }

        /// The rows changed: the ones on screen are measured in the layout pass before the next frame. At an
        /// estimated height the view centers its content, and the text jumps when the real height lands (#26).
        private var measureBeforeDraw = false

        private func scrollWillLayout() {
            guard let sv = scroll, sv.bounds.width > 0, !adjusting else { return }
            if abs(sv.contentInset.bottom - max(0, floatingInset)) > 0.5 { setBottomInset(floatingInset) }
            followTopInset(sv)
            // [chat-ui] Cadre plus court ou plus haut (clavier, composer) : on reste collé à la fin si on y était.
            if abs(sv.bounds.height - lastHeight) > 0.5 {
                let wasStuck = stuckToEnd
                lastHeight = sv.bounds.height
                if (wasStuck || heldAnchor != nil) && !pendingEnd && !sv.isTracking {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let sv = self.scroll else { return }
                        self.adjusting = true
                        if !self.keepHeldAnchor(sv) { sv.contentOffset.y = self.endOffset(sv) }
                        self.adjusting = false
                        self.updateMounted()
                    }
                }
            }
            if abs(sv.bounds.width - lastWidth) > 0.5 {
                lastWidth = sv.bounds.width
                if !pendingEnd {
                    DispatchQueue.main.async { [weak self] in
                        self?.relayout()
                        self?.ensureMeasured(margin: 0, budget: 0)
                    }
                }
            }
            if measureBeforeDraw {
                measureBeforeDraw = false
                if !pendingEnd { ensureMeasured(margin: 0, budget: 0) }
            }
            guard pendingEnd, !ids.isEmpty else { return }
            pendingEnd = false
            adjusting = true
            measureTail()
            rebuild()
            sv.contentOffset.y = endOffset(sv)
            updateMounted()
            adjusting = false
            applyOpenAnchor() // [w4]
            schedulePrewarm(after: 0.25)
            if MobileTimelineMetrics.enabled, !openRecorded, ids.count > 2 {
                openRecorded = true
                MobileTimelineMetrics.set("open_ms", Int(MobileTimelineMetrics.sinceLaunchMs()))
                MobileTimelineMetrics.set("mem_open_mb", MobileTimelineMetrics.footprintMB())
            }
        }

        /// Ouverture : mesure seulement les dernières lignes (un écran et demi), le reste se fait au repos.
        private func measureTail() {
            guard let sv = scroll else { return }
            var acc: CGFloat = 0
            var i = ids.count - 1
            while i >= 0 && acc < sv.bounds.height * 1.5 {
                measure(ids[i])
                acc += height(ids[i]) + spacing
                i -= 1
            }
        }

        // MARK: Préchauffage au repos

        private func schedulePrewarm(after delay: TimeInterval) {
            guard !prewarmScheduled else { return }
            prewarmScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.prewarmScheduled = false
                self?.prewarmTick()
            }
        }

        private func prewarmTick() {
            guard let sv = scroll, sv.window != nil, sv.bounds.width > 0, !ys.isEmpty else { return }
            // Pas pendant un défilement (geste, inertie ou défilement programmé récent).
            if sv.isTracking || sv.isDecelerating || sv.isDragging || CACurrentMediaTime() - lastScrollTime < 0.15 {
                schedulePrewarm(after: 0.2)
                return
            }
            let w = width
            let center = min(firstIndex(maxYAbove: sv.contentOffset.y + sv.bounds.height / 2), ids.count - 1)
            let start = CACurrentMediaTime()
            var did = false
            var remaining = false
            var step = 0
            // Vers le haut et le bas à la fois, en partant de l'écran, sur une fenêtre de lignes autour de
            // l'écran seulement : un fil de 3 000 tours ne mesure pas tout son historique au repos. Le reste
            // est mesuré à l'approche (scrollViewDidScroll), et estimé d'ici là.
            let limit = min(ids.count, Self.prewarmRows)
            batch {
                outer: while step < limit {
                    for i in [center - step, center + step] where i >= 0 && i < ids.count {
                        if heights.height(ids[i], width: w) == nil {
                            if CACurrentMediaTime() - start > 0.005 { remaining = true; break outer }
                            measure(ids[i])
                            did = true
                        }
                    }
                    step += 1
                }
            }
            _ = did
            if remaining {
                schedulePrewarm(after: 0.03)
                return
            }
            // Tout est mesuré : monte au repos les vues des écrans autour (dans la fenêtre gardée), par petits lots
            // (premier rendu fait hors geste).
            let b = sv.bounds
            let m: CGFloat = 4
            let near = indices(minY: b.minY - b.height * m, maxY: b.maxY + b.height * m)
            let mountStart = CACurrentMediaTime()
            var more = false
            for i in near where !mounted.contains(ids[i]) {
                if CACurrentMediaTime() - mountStart > 0.004 { more = true; break }
                let id = ids[i]
                let host = host(for: id)
                host.view.frame = frame(i, width: b.width)
                host.view.isHidden = true
                add(host.view, to: sv)
                mounted.insert(id)
            }
            updateAccessibility()
            if more { schedulePrewarm(after: 0.03) }
        }

        /// Vues montées au plus (montées à 1,5 écran du bord visible, démontées par les plus lointaines).
        static let maxMounted = 120
        static let prewarmRows = 60

        // MARK: Défilement

        private func distanceToEnd(_ s: UIScrollView) -> CGFloat {
            s.contentSize.height + s.adjustedContentInset.bottom - (s.contentOffset.y + s.bounds.height)
        }

        private func endOffset(_ s: UIScrollView) -> CGFloat {
            max(-s.adjustedContentInset.top, s.contentSize.height + s.adjustedContentInset.bottom - s.bounds.height)
        }

        /// The connection chip opens or closes above the messages (#8): a chat at rest at its top moves with it,
        /// so its first message is never under the chip.
        private func followTopInset(_ sv: UIScrollView) {
            let now = sv.adjustedContentInset.top
            defer { lastTopInset = now }
            guard let before = lastTopInset, abs(now - before) > 0.5, !pendingEnd, !sv.isTracking, !sv.isDecelerating,
                  sv.contentOffset.y <= 1 - before else { return }
            sv.contentOffset.y = -now
        }

        /// A row above or on screen got shorter (an image going from its 4:3 placeholder to its real
        /// ratio) while the view was not stuck to the end (open anchor, user scrolled): the content
        /// shrank under the offset and left a blank screen above the composer until the next scroll.
        /// Keeps the offset within the content; an offset higher up (user reading history) is untouched.
        private func clampPastEnd(_ sv: UIScrollView) {
            guard !sv.isTracking, !sv.isDecelerating else { return }
            let end = endOffset(sv)
            if sv.contentOffset.y > end + 0.5 { sv.contentOffset.y = end }
        }

        func scrollToEnd(animated: Bool) {
            guard let sv = scroll, !ids.isEmpty, sv.bounds.width > 0 else { return }
            scrollTarget = nil
            heldAnchor = nil
            adjusting = true
            measureTail()
            rebuild()
            adjusting = false
            sv.setContentOffset(CGPoint(x: 0, y: endOffset(sv)), animated: animated)
        }

        /// Défile jusqu'à une ligne par son id, centrée à l'écran. Marche avec la virtualisation : la ligne et
        /// ses voisines sont mesurées d'abord (positions exactes même loin dans l'historique), et la fin de
        /// l'animation recentre si une mesure a déplacé la ligne entre-temps.
        @discardableResult
        func scrollTo(id: String, animated: Bool) -> Bool {
            guard let sv = scroll, sv.bounds.width > 0, let i = index[id], i < ys.count else { return false }
            batch {
                for k in max(0, i - 3)...min(ids.count - 1, i + 3) { measure(ids[k]) }
            }
            scrollTarget = animated ? id : nil
            heldAnchor = nil
            sv.setContentOffset(CGPoint(x: 0, y: centeredOffset(i, sv)), animated: animated)
            return true
        }

        private func centeredOffset(_ i: Int, _ sv: UIScrollView) -> CGFloat {
            let visible = sv.bounds.height - sv.adjustedContentInset.top - sv.adjustedContentInset.bottom
            let y = ys[i] + min(hs[i], visible) / 2 - visible / 2 - sv.adjustedContentInset.top
            return min(max(-sv.adjustedContentInset.top, y), endOffset(sv))
        }

        func scrollViewDidEndScrollingAnimation(_ s: UIScrollView) {
            defer { schedulePrewarm(after: 0.15) }
            guard let id = scrollTarget, let i = index[id], i < ys.count else { return }
            scrollTarget = nil
            let y = centeredOffset(i, s)
            if abs(y - s.contentOffset.y) > 2 {
                adjusting = true
                s.contentOffset.y = y
                adjusting = false
                ensureMeasured(margin: 0, budget: 0)
                adjusting = true
                updateMounted()
                adjusting = false
            }
            checkFocus()
        }

        /// La ligne suivie est-elle à l'écran ? Prévient au changement seulement.
        func checkFocus() {
            guard let sv = scroll else { return }
            var away = false
            if let id = focusId, let i = index[id], i < ys.count {
                let topY = sv.contentOffset.y + sv.adjustedContentInset.top
                let bottomY = sv.contentOffset.y + sv.bounds.height - sv.adjustedContentInset.bottom
                away = ys[i] + hs[i] < topY || ys[i] > bottomY
            }
            if away != focusAway {
                focusAway = away
                // Hors de la mise à jour de vue SwiftUI en cours (l'état observé change).
                let cb = onFocusAway
                DispatchQueue.main.async { cb(away) }
            }
        }

        func scrollViewDidScroll(_ s: UIScrollView) {
            if !adjusting { lastScrollTime = CACurrentMediaTime() }
            if !adjusting && !pendingEnd {
                // Lignes qui vont entrer à l'écran : mesurées un écran à l'avance, budget court pendant le geste.
                ensureMeasured(margin: s.bounds.height, budget: 0.002)
                adjusting = true
                updateMounted()
                adjusting = false
            }
            if focusId != nil { checkFocus() }
            if !adjusting { stuckToEnd = distanceToEnd(s) < 2 }
            reportPosition(s)
            let isFar = distanceToEnd(s) > 240
            if isFar != far {
                far = isFar
                onFarFromEnd(isFar)
            }
        }

        func scrollViewWillBeginDragging(_ s: UIScrollView) {
            scrollTarget = nil
            userDragged = true
            heldAnchor = nil
        }
        func scrollViewShouldScrollToTop(_ s: UIScrollView) -> Bool {
            heldAnchor = nil
            return true
        }
        func scrollViewDidEndDecelerating(_ s: UIScrollView) { schedulePrewarm(after: 0.15) }
        func scrollViewDidEndDragging(_ s: UIScrollView, willDecelerate: Bool) {
            if !willDecelerate { schedulePrewarm(after: 0.15) }
        }
    }
}

/// Défilement du fil : prévient le coordinateur avant chaque mise en page (largeur connue, ouverture).
final class MobileTimelineScrollView: UIScrollView {
    var onLayout: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        if #available(iOS 26.0, *) { topEdgeEffect.style = .soft } // Liquid Glass header: blur and fade, no band
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// iOS 26: the navigation bar draws its soft scroll edge over the content scroll view of its view
    /// controller. SwiftUI only registers its own ScrollViews, so this UIKit feed names itself to the hosting
    /// controllers above it; without it the text ran crisp under the clear header.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        var responder: UIResponder? = next
        while let r = responder, !(r is UIViewController) { responder = r.next }
        var vc = responder as? UIViewController
        while let c = vc, !(c is UINavigationController), !(c is UITabBarController) {
            c.setContentScrollView(self, for: .top)
            vc = c.parent
        }
    }

    override func layoutSubviews() {
        onLayout?()
        super.layoutSubviews()
    }
}

/// Display link à un coup : `action` à la prochaine image après `schedule()` (en pause entre deux).
@MainActor
final class MobileTimelineFrameTick: NSObject {
    private var link: CADisplayLink?
    private let action: () -> Void

    init(_ action: @escaping () -> Void) { self.action = action }

    func schedule() {
        if let link { link.isPaused = false; return }
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func tick() {
        link?.isPaused = true
        action()
    }

    func invalidate() {
        link?.invalidate()
        link = nil
    }
}

/// Vue SwiftUI d'une ligne, gardée tant que la ligne existe.
@MainActor
final class MobileTimelineHost {
    let view: UIView & UIContentView
    var token: MobileTimelineToken?
    init(view: UIView & UIContentView, token: MobileTimelineToken?) {
        self.view = view
        self.token = token
    }
}

/// Contenu d'une ligne : posé en haut à sa hauteur idéale pour la largeur donnée, hauteur rapportée à
/// chaque changement. Un `Layout` plutôt que onGeometryChange : il ne dépend que de la taille, pas de la
/// position dans la fenêtre (onGeometryChange se réévaluait à chaque image du défilement).
struct MobileTimelineHosted: View {
    let id: String
    let content: AnyView
    let lead: CGFloat
    let report: (String, CGFloat) -> Void

    var body: some View {
        MobileTimelineHeightLayout(id: id, report: report) { content.id(id) }
            .padding(.top, lead)
            // Conteneur d'accessibilité : sans lui, la vue hôte (comportement de cellule de
            // UIHostingConfiguration) donne au premier élément de la ligne le cadre de toute la ligne. Un pli
            // "Worked for" ouvert avait ainsi un bouton couvrant son contenu déplié (perf.md 10.7).
            .accessibilityElement(children: .contain)
    }
}

struct MobileTimelineHeightLayout: Layout {
    let id: String
    let report: (String, CGFloat) -> Void

    /// Last height reported, and for which row: a recycled view keeps its cache, and a new row as tall
    /// as the one before it must still report its height.
    final class Cache { var id = ""; var last: CGFloat = -1 }
    func makeCache(subviews: Subviews) -> Cache { Cache() }
    func updateCache(_ cache: inout Cache, subviews: Subviews) {}

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let v = subviews.first else { return .zero }
        let s = v.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        // On screen the content takes the height of its row. Taller than the row, as when an answer gets a new line and
        // the row grows a frame later, it was centered over it: the whole text went up half a line, then back (#23).
        if let row = proposal.height, row > 0, row.isFinite { return CGSize(width: proposal.width ?? s.width, height: row) }
        return CGSize(width: proposal.width ?? s.width, height: s.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard let v = subviews.first else { return }
        let p = ProposedViewSize(width: bounds.width, height: nil)
        let h = v.sizeThatFits(p).height
        v.place(at: bounds.origin, anchor: .topLeading, proposal: p)
        if cache.id != id || abs(h - cache.last) > 0.25 {
            cache.id = id
            cache.last = h
            let id = id, report = report
            DispatchQueue.main.async { report(id, h) }
        }
    }
}

/// Hauteurs mesurées, par id de ligne et largeur.
final class MobileTimelineHeights {
    private var store: [String: (width: CGFloat, height: CGFloat)] = [:]
    func height(_ id: String, width: CGFloat) -> CGFloat? {
        guard let e = store[id], abs(e.width - width) < 0.5 else { return nil }
        return e.height
    }
    func set(_ id: String, width: CGFloat, height: CGFloat) { store[id] = (width, height) }
    func forget(_ ids: [String]) { for id in ids { store[id] = nil } }
}

/// Mesures du fil long (perf.md section 11). Inactives sans `-FONDATION_TIMELINE_METRICS 1` ni
/// `-FONDATION_PRELOAD_EARLIER <items>` : aucun coût en usage normal.
///
/// `-FONDATION_PRELOAD_EARLIER <items>` rejoue le bouton "Load earlier activity" (pages de 80 items, comme
/// l'appui) jusqu'à avoir `<items>` items en mémoire ou le début du fil, puis lance la sonde d'images
/// (`-FONDATION_FRAME_PROBE`) si elle est demandée. Écrit Documents/timeline-metrics.json.
@MainActor
enum MobileTimelineMetrics {
    static let preloadTarget = UserDefaults.standard.integer(forKey: "FONDATION_PRELOAD_EARLIER")
    static let enabled = preloadTarget > 0 || UserDefaults.standard.bool(forKey: "FONDATION_TIMELINE_METRICS")
    static private(set) var preloadDone = false
    private static var data: [String: Any] = [:]
    private static var writeScheduled = false
    private static var preloading: String?

    static func set(_ key: String, _ value: Any) {
        guard enabled else { return }
        data[key] = value
        guard !writeScheduled else { return }
        writeScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            writeScheduled = false
            guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
                  let json = try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys]) else { return }
            try? json.write(to: dir.appendingPathComponent("timeline-metrics.json"))
        }
    }

    /// Millisecondes depuis le lancement du processus.
    static func sinceLaunchMs() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let tv = info.kp_proc.p_starttime
        let start = Double(tv.tv_sec) + Double(tv.tv_usec) / 1e6
        return (Date().timeIntervalSince1970 - start) * 1000
    }

    /// Empreinte physique du processus (MB), comme `footprint`.
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return -1 }
        return (Double(info.phys_footprint) / 1_048_576 * 10).rounded() / 10
    }

    // Plus longue image pendant le préchargement (coût d'une page plus ancienne sur le thread principal).
    private static var link: CADisplayLink?
    private static var linkTarget: LinkTarget?
    private final class LinkTarget: NSObject {
        var last: CFTimeInterval = 0
        var maxMs: Double = 0
        var over50 = 0
        @objc func tick(_ l: CADisplayLink) {
            if last > 0 {
                let dt = (l.timestamp - last) * 1000
                maxMs = max(maxMs, dt)
                if dt > 50 { over50 += 1 }
            }
            last = l.timestamp
        }
    }

    static func preloadEarlier(store: FondationStoreViewModel, threadId: String) async {
        guard preloadTarget > 0, preloading == nil, !preloadDone else { return }
        // Seulement le thread demandé au lancement (le dernier thread ouvert peut s'afficher d'abord).
        if let wanted = UserDefaults.standard.string(forKey: "FONDATION_THREAD"), wanted != threadId { return }
        preloading = threadId
        // Tâche détachée de la vue : un `.task` est annulé quand la vue est reconstruite.
        Task { @MainActor in await runPreload(store: store, threadId: threadId) }
    }

    private static func runPreload(store: FondationStoreViewModel, threadId: String) async {
        for _ in 0..<200 {
            if let p = store.currentPage, p.thread.id == threadId { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        try? await Task.sleep(for: .seconds(1.5))
        let target = LinkTarget()
        let l = CADisplayLink(target: target, selector: #selector(LinkTarget.tick(_:)))
        l.add(to: .main, forMode: .common)
        link = l; linkTarget = target
        let t0 = CACurrentMediaTime()
        var steps = 0
        var misses = 0
        while steps < 2_000 {
            guard let page = store.currentPage, page.thread.id == threadId else {
                // Page en cours de rechargement (sélection, flux du démon) : on attend.
                misses += 1
                if misses > 100 { break }
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            guard page.hasEarlier, page.items.count < preloadTarget,
                  let before = page.gapBeforeOrdinal ?? page.items.first?.ordinal else { break }
            await store.loadThread(threadId, includeDiff: false, beforeOrdinal: before)
            steps += 1
            // Laisse passer une image : la mise à jour de la liste se fait comme après un appui.
            try? await Task.sleep(for: .milliseconds(16))
        }
        try? await Task.sleep(for: .seconds(1))
        l.invalidate(); link = nil
        set("preload_ms", Int((CACurrentMediaTime() - t0) * 1000))
        set("preload_steps", steps)
        set("preload_items", store.currentPage?.items.count ?? 0)
        set("preload_max_frame_ms", Int(target.maxMs))
        set("preload_frames_over_50ms", target.over50)
        set("mem_after_preload_mb", footprintMB())
        linkTarget = nil
        preloadDone = true
        // Laisse le préchauffage au repos se faire, puis mesure la mémoire stabilisée et lance la sonde.
        try? await Task.sleep(for: .seconds(3))
        set("mem_settled_mb", footprintMB())
        MobileFrameProbe.shared.startIfRequested()
        try? await Task.sleep(for: .seconds(20))
        set("mem_after_scroll_mb", footprintMB())
    }
}
