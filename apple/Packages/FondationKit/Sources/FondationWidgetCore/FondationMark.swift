import SwiftUI

// The Fondation mark as vectors, for the apps, the widgets and the Live Activities. Its motion while an
// agent works is in FondationKit (FondationWorkingMark.swift).

/// One part of the Fondation mark, in the 100 x 100 space of the SVG, scaled to fit the rect.
public struct FondationMarkShape: Shape {
    public enum Part: Sendable { case left, right, facet }
    public let part: Part

    public init(_ part: Part) { self.part = part }

    /// Points of each part in the SVG space.
    static func points(_ part: Part) -> [CGPoint] {
        switch part {
        case .left: [CGPoint(x: 48.4, y: 9), CGPoint(x: 35.5, y: 65), CGPoint(x: 36.6, y: 72.5), CGPoint(x: 48.4, y: 91)]
        case .right: [CGPoint(x: 51.6, y: 9), CGPoint(x: 64.5, y: 65), CGPoint(x: 63.4, y: 72.5), CGPoint(x: 51.6, y: 91)]
        case .facet: [CGPoint(x: 48.4, y: 9), CGPoint(x: 44.5, y: 26), CGPoint(x: 48.4, y: 30)]
        }
    }

    /// Bounds of the whole mark in the SVG space: the spine sits on the vertical centre.
    static let bounds = CGRect(x: 35.5, y: 9, width: 29, height: 82)

    public func path(in rect: CGRect) -> Path {
        let b = Self.bounds
        let k = min(rect.width / b.width, rect.height / b.height)
        let ox = rect.midX - b.midX * k, oy = rect.midY - b.midY * k
        var p = Path()
        p.addLines(Self.points(part).map { CGPoint(x: ox + $0.x * k, y: oy + $0.y * k) })
        p.closeSubpath()
        return p
    }
}

/// The mark at rest, in one color: the logo a Live Activity shows, without a container.
public struct FondationMark: View {
    let height: CGFloat

    public init(height: CGFloat) { self.height = height }

    /// Width over height of the mark.
    public static let ratio = FondationMarkShape.bounds.width / FondationMarkShape.bounds.height

    public var body: some View {
        ZStack {
            FondationMarkShape(.left).opacity(0.6)
            FondationMarkShape(.right)
        }
        .foregroundStyle(.primary)
        .frame(width: (height * Self.ratio).rounded(.up), height: height)
        .accessibilityLabel("Fondation")
    }
}
