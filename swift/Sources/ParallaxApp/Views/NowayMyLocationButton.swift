#if os(iOS)
import SwiftUI

/// The My Location control shared by the map and the globe, so both look and
/// behave the same: it shows progress while a fix is requested and it is
/// dimmed when access is denied (a tap explains how to restore it).
struct NowayMyLocationButton: View {
    let userLocation: NowayUserLocation
    /// Called once the person taps it; the owner decides where the camera goes.
    var waitingForCamera = false
    var status = ""
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if userLocation.isRequesting || waitingForCamera {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: "location.fill")
                        .font(.system(size: 13, weight: .semibold))
                }
            }
            .frame(width: 24, height: 24)
        }
        .buttonStyle(.glassProminent)
        .buttonBorderShape(.circle)
        .tint(.blue)
        .disabled(userLocation.isRequesting)
        .opacity(userLocation.isDenied ? 0.5 : 1)
        .accessibilityIdentifier("noway.map.myLocation")
        .accessibilityLabel(NowayLocalized("My Location"))
        .accessibilityValue(status)
    }
}
#endif
