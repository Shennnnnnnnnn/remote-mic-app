import SwiftUI

/// Crisp vector illustration of the JMGO Controller matching the physical hardware layout.
///
/// Button centers align directly with `RemoteMappingLayout.jmgoButtonPlacements` and
/// `RemoteMappingLayout.jmgoVoiceAnchor` so canvas callout lines land dead-center on every key.
struct JMGORemoteGraphic: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let bodyWidth = w * 0.56
            let bodyHeight = h * 0.94
            let bodyRadius = bodyWidth * 0.21

            ZStack {
                // Matte off-white remote chassis with subtle depth
                RoundedRectangle(cornerRadius: bodyRadius, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(white: 0.96),
                                Color(white: 0.92),
                                Color(white: 0.89),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: bodyRadius, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.18), radius: 8, x: 0, y: 4)
                    .frame(width: bodyWidth, height: bodyHeight)

                // Top-left: Power button (0.355, 0.095)
                keyCircle(diameter: bodyWidth * 0.22)
                    .overlay(
                        Image(systemName: "power")
                            .font(.system(size: max(8, bodyWidth * 0.11), weight: .semibold))
                            .foregroundStyle(Color(red: 0.84, green: 0.36, blue: 0.28))
                    )
                    .position(x: w * 0.355, y: h * 0.095)

                // Top-right: Voice mic pill (0.625, 0.095)
                Capsule()
                    .fill(Color(white: 0.95))
                    .overlay(Capsule().strokeBorder(Color.black.opacity(0.16), lineWidth: 0.8))
                    .frame(width: bodyWidth * 0.32, height: bodyWidth * 0.19)
                    .overlay(
                        Image(systemName: "mic")
                            .font(.system(size: max(8, bodyWidth * 0.10), weight: .medium))
                            .foregroundStyle(Color(white: 0.34))
                    )
                    .position(x: w * 0.625, y: h * 0.095)

                // Center D-Pad ring (center 0.50, 0.255)
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(white: 0.56), Color(white: 0.46)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.8))
                    .frame(width: bodyWidth * 0.78, height: bodyWidth * 0.78)
                    .position(x: w * 0.500, y: h * 0.255)

                // Inner OK circle
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color(white: 0.52), Color(white: 0.48)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.22), lineWidth: 0.9))
                    .frame(width: bodyWidth * 0.34, height: bodyWidth * 0.34)
                    .position(x: w * 0.500, y: h * 0.255)

                // Middle-left: Back (dark gray circle, 0.365, 0.415)
                Circle()
                    .fill(Color(white: 0.48))
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.8))
                    .frame(width: bodyWidth * 0.24, height: bodyWidth * 0.24)
                    .overlay(
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: max(7, bodyWidth * 0.09), weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.72))
                    )
                    .position(x: w * 0.365, y: h * 0.415)

                // Middle-right: Home (dark gray circle, 0.635, 0.415)
                Circle()
                    .fill(Color(white: 0.48))
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.18), lineWidth: 0.8))
                    .frame(width: bodyWidth * 0.24, height: bodyWidth * 0.24)
                    .overlay(
                        Image(systemName: "house")
                            .font(.system(size: max(7, bodyWidth * 0.09), weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.72))
                    )
                    .position(x: w * 0.635, y: h * 0.415)

                // Lower-left: Apps (4-square icon, 0.355, 0.515)
                keyCircle(diameter: bodyWidth * 0.23)
                    .overlay(
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: max(7, bodyWidth * 0.095), weight: .medium))
                            .foregroundStyle(Color(white: 0.36))
                    )
                    .position(x: w * 0.355, y: h * 0.515)

                // Lower-center: Volume + / - vertical pill (0.500, 0.548)
                Capsule()
                    .fill(Color(white: 0.95))
                    .overlay(Capsule().strokeBorder(Color.black.opacity(0.16), lineWidth: 0.8))
                    .frame(width: bodyWidth * 0.21, height: bodyWidth * 0.58)
                    .overlay(
                        VStack {
                            Text("+")
                                .font(.system(size: max(8, bodyWidth * 0.11), weight: .medium))
                                .foregroundStyle(Color(white: 0.36))
                            Spacer(minLength: 0)
                            Text("−")
                                .font(.system(size: max(8, bodyWidth * 0.11), weight: .medium))
                                .foregroundStyle(Color(white: 0.36))
                        }
                        .padding(.vertical, max(4, bodyWidth * 0.06))
                    )
                    .position(x: w * 0.500, y: h * 0.548)

                // Lower-right: Menu (3 horizontal lines, 0.645, 0.515)
                keyCircle(diameter: bodyWidth * 0.23)
                    .overlay(
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: max(7, bodyWidth * 0.095), weight: .medium))
                            .foregroundStyle(Color(white: 0.36))
                    )
                    .position(x: w * 0.645, y: h * 0.515)

                // Bottom JMGO brand mark
                Text("JMGO")
                    .font(.system(size: max(8, bodyWidth * 0.11), weight: .semibold, design: .rounded))
                    .tracking(1.0)
                    .foregroundStyle(Color(white: 0.32))
                    .position(x: w * 0.500, y: h * 0.875)
            }
        }
    }

    private func keyCircle(diameter: CGFloat) -> some View {
        Circle()
            .fill(Color(white: 0.95))
            .overlay(Circle().strokeBorder(Color.black.opacity(0.16), lineWidth: 0.8))
            .frame(width: diameter, height: diameter)
    }
}
