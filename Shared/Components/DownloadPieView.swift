//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI

/// A circle outline that fills in like a pie as `progress` goes from 0 to 1.
struct DownloadPieView: View {

    let progress: Double

    var body: some View {
        ZStack {
            Circle()
                .stroke(lineWidth: 1.75)

            PieSlice(progress: progress)
                .padding(3.5)
        }
        .frame(width: 22, height: 22)
        .animation(.linear(duration: 0.2), value: progress)
    }
}

private struct PieSlice: Shape {

    var progress: Double

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let clamped = min(max(progress, 0), 1)
        let center = CGPoint(x: rect.midX, y: rect.midY)

        var path = Path()
        path.move(to: center)
        path.addArc(
            center: center,
            radius: min(rect.width, rect.height) / 2,
            startAngle: .degrees(-90),
            endAngle: .degrees(-90 + 360 * clamped),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}
