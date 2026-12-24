import FondationWidgetCore
import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

// [IOS-3] Rich preview of an approval notification (long press or expand): who asks, the command
// in monospace or the bot's screen with the target ringed, and "notes-app · MacBook Pro · 2 min ago".
// Same hierarchy as the approval card ([CORE-1]): calm grey header, amber only on the risk line
// (destructive or outside the project, ApprovalSummary.risk) and on the ringed target. Reads only
// the notification: `userInfo` keys of ApprovalNotificationPayload and the capture the app copied
// to the app group.

final class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private var host: UIHostingController<ApprovalNotificationView>?

    func didReceive(_ notification: UNNotification) {
        let c = notification.request.content
        let payload = ApprovalNotificationPayload.parse(c.userInfo)
        var image: UIImage?
        if let file = payload.previewFile, let dir = ApprovalNotificationPayload.previewDirectory() {
            image = UIImage(contentsOfFile: dir.appendingPathComponent(file).path)
        }
        let model = ApprovalNotificationView.Model(
            title: c.title, body: c.body, payload: payload, image: image,
            context: ApprovalNotificationPayload.contextLine(source: payload.source, machine: payload.machine, date: notification.date))
        let view = ApprovalNotificationView(model: model)
        if let host {
            host.rootView = view
        } else {
            let h = UIHostingController(rootView: view)
            h.view.backgroundColor = .clear
            addChild(h)
            h.view.translatesAutoresizingMaskIntoConstraints = false
            self.view.addSubview(h.view)
            NSLayoutConstraint.activate([
                h.view.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
                h.view.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
                h.view.topAnchor.constraint(equalTo: self.view.topAnchor),
                h.view.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
            ])
            h.didMove(toParent: self)
            host = h
        }
        let width = self.view.bounds.width > 0 ? self.view.bounds.width : 360
        let size = host?.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)) ?? .zero
        preferredContentSize = CGSize(width: width, height: ceil(size.height))
    }
}

struct ApprovalNotificationView: View {
    struct Model {
        var title: String
        var body: String
        var payload: ApprovalNotificationPayload.Content
        var image: UIImage?
        var context: String
    }

    let model: Model
    @Environment(\.colorScheme) private var scheme

    /// [CORE-2] The single amber (#9C5B00 light, #E0A030 dark): risk line and ringed target only.
    private var needsYou: Color {
        scheme == .dark ? Color(red: 0xE0 / 255, green: 0xA0 / 255, blue: 0x30 / 255)
            : Color(red: 0x9C / 255, green: 0x5B / 255, blue: 0x00 / 255)
    }

    private var risk: ApprovalSummary.Risk? { ApprovalSummary.risk(command: model.payload.command, path: nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !model.body.isEmpty {
                Text(model.body)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let secret = model.payload.secret {
                Text(secret).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            if let command = model.payload.command {
                Text(command)
                    .font(.system(size: 13, design: .monospaced))
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .accessibilityLabel("Command: \(command)")
            }
            if let risk {
                Label(risk.label, systemImage: risk.systemImage)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(needsYou)
                    .accessibilityLabel("Warning: \(risk.label)")
            }
            if let image = model.image { capture(image) }
            Text(model.context)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var header: some View {
        HStack(spacing: 10) {
            avatar
            VStack(alignment: .leading, spacing: 2) {
                Text(ApprovalWords.header)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(model.title)
                    .font(.headline)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var avatar: some View {
        if let bot = model.payload.botName {
            Text(String(bot.prefix(1)).uppercased())
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.accentColor))
                .accessibilityHidden(true)
        } else {
            Image(systemName: "folder.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color(uiColor: .secondarySystemFill)))
                .accessibilityHidden(true)
        }
    }

    private func capture(_ image: UIImage) -> some View {
        let aspect = image.size.height > 0 ? image.size.width / image.size.height : 16.0 / 10.0
        return Image(uiImage: image)
            .resizable()
            .aspectRatio(aspect, contentMode: .fit)
            .overlay {
                if let t = model.payload.previewTarget, t.count == 4 {
                    GeometryReader { geo in
                        let r = CGRect(x: t[0] * geo.size.width, y: t[1] * geo.size.height,
                                       width: t[2] * geo.size.width, height: t[3] * geo.size.height)
                        RoundedRectangle(cornerRadius: 3)
                            .stroke(needsYou, lineWidth: 2)
                            .frame(width: max(r.width, 4), height: max(r.height, 4))
                            .position(x: r.midX, y: r.midY)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.primary.opacity(0.12), lineWidth: 1))
            .frame(maxHeight: 240)
            .accessibilityLabel("Screen of the Mac, the target of the action is circled")
    }
}
