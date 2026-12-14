// Boutons de droite du composer iOS, copiés de l'app native T3 :
// ComposerDictationControl.tsx (micro), ComposerToolbar.tsx ComposerActionButton + SendActionButton
// de ThreadComposer.tsx (Send / Queue / Steer now, Stop agent).
import SwiftUI
import UIKit
import FondationKit

/// Micro du composer : "Start dictation", "Stop voice input", "Preparing voice input" (roue),
/// appui long ou action d'accessibilité "Cancel dictation" pendant la préparation ou l'écoute.
struct MobileDictationButton: View {
    @Environment(\.colorScheme) private var scheme
    let dictation: MobileDictation
    var disabled = false
    let onText: (String) -> Void

    private var busy: Bool { dictation.preparing }
    private var label: String {
        busy ? "Preparing voice input" : (dictation.recording ? "Stop voice input" : "Start dictation")
    }

    var body: some View {
        Button {
            if dictation.recording { dictation.stop() } else if !busy { dictation.start(onText: onText) }
        } label: {
            ZStack {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: dictation.recording ? "stop.fill" : "mic")
                        .font(.system(size: 18))
                        .foregroundStyle(dictation.recording ? T3M.danger : T3M.muted)
                }
            }
            .frame(width: 36, height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!busy && !dictation.recording && disabled)
        .simultaneousGesture(LongPressGesture().onEnded { _ in
            if busy || dictation.recording { dictation.cancel() }
        })
        .accessibilityLabel(label)
        .accessibilityAction(named: "Cancel dictation") {
            if busy || dictation.recording { dictation.cancel() }
        }
    }
}

/// Suite d'un tour en cours : file d'attente ou réorientation (T3 FOLLOW_UP_ACTION_*).
enum MobileFollowUp: String {
    case queue, steer
    var title: String { self == .queue ? "Queue" : "Steer now" }
    var subtitle: String { self == .queue ? "Run after the current turn" : "Interrupt what the agent is doing" }
    var icon: String { self == .queue ? "list.number" : "arrow.turn.left.up" }
    var other: MobileFollowUp { self == .queue ? .steer : .queue }
}

/// Bouton d'action du composer : "Stop agent" (danger) quand l'agent travaille et que le brouillon est
/// vide ; sinon envoi. Pendant un tour, l'envoi suit le réglage Follow-up et un appui long ouvre
/// "Choose how to send this message" (Queue / Steer now).
struct MobileComposerActionButton: View {
    let working: Bool
    let canSend: Bool
    let followUp: MobileFollowUp
    let onSend: (MobileFollowUp?) -> Void
    let onStop: () -> Void
    /// [ios-threads] T3 ThreadComposer: `accessibilityLabel={sendBlockedReason ?? sendLabel}`.
    var blockedReason: String? = nil

    var body: some View {
        if working, let blockedReason, blockedReason == "Saving…" {
            // [threads-B1] T3 ThreadComposer: a queued edit being saved keeps a disabled send button labelled "Saving…".
            circle(icon: "arrow.up", fill: T3.hex(0x3A3A3A), tint: T3M.muted)
                .accessibilityElement().accessibilityLabel(blockedReason).accessibilityAddTraits(.isButton)
        } else if working && !canSend {
            Button(action: onStop) {
                circle(icon: "stop.fill", fill: T3.hex(0x301214), tint: T3M.danger)
            }
            .buttonStyle(MobileOpacityPress())
            .accessibilityLabel("Stop agent")
        } else if working {
            Menu {
                Section("Choose how to send this message") {
                    ForEach([followUp, followUp.other], id: \.rawValue) { action in
                        Button { onSend(action) } label: {
                            Label {
                                Text(action.title)
                                Text(action.subtitle)
                            } icon: {
                                if action == followUp { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            } label: {
                circle(icon: followUp.icon, fill: T3M.primary, tint: .white)
            } primaryAction: {
                onSend(nil)
            }
            .accessibilityLabel(followUp.title)
            .accessibilityHint("Choose how to send this message")
        } else {
            Button { onSend(nil) } label: {
                circle(icon: "arrow.up", fill: canSend ? T3M.primary : T3.hex(0x3A3A3A), tint: canSend ? .white : T3M.muted)
            }
            .buttonStyle(MobileOpacityPress())
            .disabled(!canSend)
            .accessibilityLabel(blockedReason ?? "Send")
        }
    }

    private func circle(icon: String, fill: Color, tint: Color) -> some View {
        Image(systemName: icon)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 36, height: 36)
            .background(fill, in: Circle())
            .frame(width: 40, height: 44)
            .contentShape(Rectangle())
    }
}

struct MobileOpacityPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// ControlPill "Scroll to end" de T3 : cercle 44, bordure, fond verre (glass-fallback), ombre.
struct MobileScrollToEndButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(T3M.fg)
                .frame(width: 44, height: 44)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().stroke(T3M.border, lineWidth: 1))
                .shadow(color: .black.opacity(0.1), radius: 6, y: 3)
        }
        .buttonStyle(MobileOpacityPress())
        .accessibilityLabel("Scroll to end")
    }
}
