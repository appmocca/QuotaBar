import SwiftUI

struct YosemitePalette {
    let paper: Color
    let card: Color
    let cardHover: Color
    let cardRimTop: Color
    let cardShadow: Color
    let popoverBg: Color
    let popoverShadow: Color
    let surface: Color
    let surfaceStrong: Color
    let glide: Color
    let ink: Color
    let muted: Color
    let subtle: Color
    let line: Color
    let lineStrong: Color
    let lavender: Color
    let lavenderBar: Color
    let lavenderSoft: Color
    let opencodeBar: Color
    let codexBar: Color
    let arkBar: Color
    let bailianBar: Color
    let localBar: Color
    let anthropicBar: Color
    let openaiBar: Color
    let otherAgentBar: Color
    let track: Color
    let paceTick: Color
    let amber: Color
    let amberBar: Color
    let danger: Color
    let dangerSoft: Color
    let dangerBorder: Color
    let ok: Color
    let okSoft: Color
    let okBorder: Color
    let outerBorder: Color
    let outerRimTop: Color

    static func forScheme(_ scheme: ColorScheme) -> YosemitePalette {
        if scheme == .dark {
            return YosemitePalette(
                paper: Color(red: 0.08, green: 0.08, blue: 0.09).opacity(0.68),
                card: Color(red: 0.14, green: 0.14, blue: 0.16).opacity(0.80),
                cardHover: Color(red: 0.18, green: 0.18, blue: 0.21).opacity(0.92),
                cardRimTop: Color.white.opacity(0.04),
                cardShadow: Color.black.opacity(0.32),
                popoverBg: Color(red: 0.145, green: 0.145, blue: 0.165),
                popoverShadow: Color.black.opacity(0.45),
                surface: Color.white.opacity(0.065),
                surfaceStrong: Color.white.opacity(0.11),
                glide: Color.white.opacity(0.085),
                ink: Color(red: 0.957, green: 0.957, blue: 0.961),
                muted: Color(red: 0.690, green: 0.690, blue: 0.714),
                subtle: Color(red: 0.557, green: 0.557, blue: 0.588),
                line: Color.white.opacity(0.095),
                lineStrong: Color.white.opacity(0.18),
                lavender: Color(red: 0.706, green: 0.608, blue: 1.0),
                lavenderBar: Color(red: 0.620, green: 0.498, blue: 0.976),
                lavenderSoft: Color(red: 0.706, green: 0.608, blue: 1.0).opacity(0.16),
                opencodeBar: Color(red: 0.545, green: 0.580, blue: 0.651),
                codexBar: Color(red: 0.831, green: 0.831, blue: 0.847),
                arkBar: Color(red: 0.365, green: 0.620, blue: 0.980),
                bailianBar: Color(red: 0.955, green: 0.575, blue: 0.305),
                localBar: Color(red: 0.285, green: 0.765, blue: 0.635),
                anthropicBar: Color(red: 0.875, green: 0.565, blue: 0.490),
                openaiBar: Color(red: 0.380, green: 0.695, blue: 0.715),
                otherAgentBar: Color(red: 0.630, green: 0.665, blue: 0.800),
                track: Color.white.opacity(0.11),
                paceTick: Color.white.opacity(0.88),
                amber: Color(red: 0.965, green: 0.665, blue: 0.275),
                amberBar: Color(red: 0.941, green: 0.584, blue: 0.141),
                danger: Color(red: 1.0, green: 0.435, blue: 0.415),
                dangerSoft: Color(red: 1.0, green: 0.384, blue: 0.369).opacity(0.14),
                dangerBorder: Color(red: 1.0, green: 0.384, blue: 0.369).opacity(0.30),
                ok: Color(red: 0.306, green: 0.769, blue: 0.588),
                okSoft: Color(red: 0.306, green: 0.769, blue: 0.588).opacity(0.10),
                okBorder: Color(red: 0.306, green: 0.769, blue: 0.588).opacity(0.24),
                outerBorder: Color.white.opacity(0.13),
                outerRimTop: Color.white.opacity(0.08)
            )
        }
        return YosemitePalette(
            paper: Color(red: 0.957, green: 0.957, blue: 0.965).opacity(0.72),
            card: Color.white.opacity(0.86),
            cardHover: Color.white.opacity(0.96),
            cardRimTop: Color.white.opacity(0.92),
            cardShadow: Color.black.opacity(0.045),
            popoverBg: Color.white,
            popoverShadow: Color.black.opacity(0.18),
            surface: Color(red: 0.09, green: 0.09, blue: 0.09).opacity(0.055),
            surfaceStrong: Color(red: 0.09, green: 0.09, blue: 0.09).opacity(0.09),
            glide: Color(red: 0.09, green: 0.09, blue: 0.09).opacity(0.06),
            ink: Color(red: 0.09, green: 0.09, blue: 0.09),
            muted: Color(red: 0.302, green: 0.302, blue: 0.314),
            subtle: Color(red: 0.431, green: 0.431, blue: 0.451),
            line: Color(red: 0.09, green: 0.09, blue: 0.09).opacity(0.085),
            lineStrong: Color(red: 0.09, green: 0.09, blue: 0.09).opacity(0.16),
            lavender: Color(red: 0.459, green: 0.278, blue: 0.878),
            lavenderBar: Color(red: 0.486, green: 0.337, blue: 0.910),
            lavenderSoft: Color(red: 0.459, green: 0.278, blue: 0.878).opacity(0.10),
            opencodeBar: Color(red: 0.388, green: 0.420, blue: 0.471),
            codexBar: Color(red: 0.169, green: 0.169, blue: 0.188),
            arkBar: Color(red: 0.200, green: 0.455, blue: 0.875),
            bailianBar: Color(red: 0.855, green: 0.435, blue: 0.165),
            localBar: Color(red: 0.135, green: 0.565, blue: 0.455),
            anthropicBar: Color(red: 0.745, green: 0.430, blue: 0.355),
            openaiBar: Color(red: 0.220, green: 0.505, blue: 0.525),
            otherAgentBar: Color(red: 0.460, green: 0.495, blue: 0.640),
            track: Color(red: 0.09, green: 0.09, blue: 0.09).opacity(0.085),
            paceTick: Color(red: 0.09, green: 0.09, blue: 0.09).opacity(0.78),
            amber: Color(red: 0.698, green: 0.340, blue: 0.0),
            amberBar: Color(red: 0.890, green: 0.510, blue: 0.090),
            danger: Color(red: 0.776, green: 0.157, blue: 0.157),
            dangerSoft: Color(red: 0.898, green: 0.224, blue: 0.208).opacity(0.10),
            dangerBorder: Color(red: 0.898, green: 0.224, blue: 0.208).opacity(0.24),
            ok: Color(red: 0.122, green: 0.541, blue: 0.396),
            okSoft: Color(red: 0.122, green: 0.541, blue: 0.396).opacity(0.08),
            okBorder: Color(red: 0.122, green: 0.541, blue: 0.396).opacity(0.22),
            outerBorder: Color(red: 0.09, green: 0.09, blue: 0.09).opacity(0.12),
            outerRimTop: Color.white.opacity(0.55)
        )
    }

    func agentColor(_ id: String) -> Color {
        switch id {
        case "antigravity": return lavenderBar
        case "opencode": return opencodeBar
        case "codex": return codexBar
        case "ark": return arkBar
        case "bailian": return bailianBar
        case "local": return localBar
        case "anthropic": return anthropicBar
        case "openai": return openaiBar
        default: return otherAgentBar
        }
    }

    func quotaBarColor(_ pct: Double) -> Color {
        if pct >= 90 { return danger }
        if pct >= 75 { return amberBar }
        return lavenderBar
    }

    func quotaTextColor(_ pct: Double) -> Color {
        if pct >= 90 { return danger }
        if pct >= 75 { return amber }
        return ink
    }
}

/// Custom vector brand mark: three ascending rounded-pill gauge bars.
struct BrandBarsShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let w = rect.width
        let h = rect.height
        let barW = w * 0.155
        let r = barW / 2
        let bars: [(CGFloat, CGFloat)] = [
            (w * 0.22, h * 0.36),
            (w * 0.50, h * 0.68),
            (w * 0.78, h * 0.50),
        ]
        let bottom = h * 0.84
        for (cx, bh) in bars {
            let barRect = CGRect(x: cx - barW / 2, y: bottom - bh, width: barW, height: bh)
            p.addRoundedRect(in: barRect, cornerSize: CGSize(width: r, height: r))
        }
        return p
    }
}

/// Crisp vector pin icon (zero emoji).
struct PinIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let sx = rect.width / 14.0
        let sy = rect.height / 14.0
        p.move(to: CGPoint(x: 5.0 * sx, y: 2.0 * sy))
        p.addLine(to: CGPoint(x: 9.0 * sx, y: 2.0 * sy))
        p.addLine(to: CGPoint(x: 8.5 * sx, y: 5.5 * sy))
        p.addLine(to: CGPoint(x: 10.6 * sx, y: 7.8 * sy))
        p.addLine(to: CGPoint(x: 3.4 * sx, y: 7.8 * sy))
        p.addLine(to: CGPoint(x: 5.5 * sx, y: 5.5 * sy))
        p.closeSubpath()
        return p
    }
}

struct PinStemShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let sx = rect.width / 14.0
        let sy = rect.height / 14.0
        p.move(to: CGPoint(x: 7.0 * sx, y: 7.8 * sy))
        p.addLine(to: CGPoint(x: 7.0 * sx, y: 12.2 * sy))
        return p
    }
}

/// Stroke-animatable checkmark matching allan.xin copy-morph feedback.
struct CheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.width * 0.18, y: rect.height * 0.54))
        p.addLine(to: CGPoint(x: rect.width * 0.42, y: rect.height * 0.78))
        p.addLine(to: CGPoint(x: rect.width * 0.84, y: rect.height * 0.24))
        return p
    }
}
