#if os(iOS)
import ARKit
import CoreImage
import ParallaxKit
import simd

/// Shared conversion from ARKit face anchors into the camera-debug overlay.
@MainActor
enum CameraDebugProjection {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    static func gazeDirection(
        face: ARFaceAnchor,
        eyeTransform: simd_float4x4,
        camera: ARCamera,
        orientation: UIInterfaceOrientation
    ) -> SIMD3<Float>? {
        // ARKit defines the eye transform's local +z axis as the direction from
        // the eyeball centre to the pupil.
        let pupilInWorld = face.transform * eyeTransform.columns.2
        let pupilInCamera = camera.viewMatrix(for: orientation) * SIMD4<Float>(
            pupilInWorld.x,
            pupilInWorld.y,
            pupilInWorld.z,
            0
        )
        let screenDirection = SIMD3<Float>(pupilInCamera.x, pupilInCamera.y, -pupilInCamera.z)
        let length = simd_length(screenDirection)
        guard length.isFinite, length > 1e-5 else { return nil }
        return screenDirection / length
    }

    static func snapshot(
        frame: ARFrame,
        face: ARFaceAnchor,
        orientation: UIInterfaceOrientation,
        viewport: CGSize,
        leftEye: Bool,
        eye: SIMD3<Float>,
        gaze: SIMD3<Float>?
    ) -> CameraDebugSnapshot {
        guard viewport.width > 1, viewport.height > 1 else { return CameraDebugSnapshot() }

        let leftWorld = face.transform * face.leftEyeTransform.columns.3
        let rightWorld = face.transform * face.rightEyeTransform.columns.3
        let left = frame.camera.projectPoint(
            SIMD3<Float>(leftWorld.x, leftWorld.y, leftWorld.z),
            orientation: orientation,
            viewportSize: viewport
        )
        let right = frame.camera.projectPoint(
            SIMD3<Float>(rightWorld.x, rightWorld.y, rightWorld.z),
            orientation: orientation,
            viewportSize: viewport
        )

        let screen = ScreenMetrics.current().screen(
            for: orientation.isLandscape ? .landscape : .portrait
        )
        var target: CGPoint?
        var inside = false
        var distance: Float?
        if let gaze, gaze.z < -0.02, eye.z > 0 {
            let travel = eye.z / -gaze.z
            let hit = eye + gaze * travel
            let x = 0.5 + hit.x / screen.width
            let y = 0.5 - hit.y / screen.height
            if x.isFinite, y.isFinite {
                inside = (0...1).contains(x) && (0...1).contains(y)
                target = CGPoint(x: CGFloat(min(max(x, 0), 1)), y: CGFloat(min(max(y, 0), 1)))
                distance = travel
            }
        }

        let ipd = simd_distance(
            SIMD3<Float>(leftWorld.x, leftWorld.y, leftWorld.z),
            SIMD3<Float>(rightWorld.x, rightWorld.y, rightWorld.z)
        )
        let leftPoint = normalisedViewPoint(left, viewport: viewport)
        let rightPoint = normalisedViewPoint(right, viewport: viewport)
        let centre: CGPoint?
        if let leftPoint, let rightPoint {
            centre = CGPoint(x: (leftPoint.x + rightPoint.x) / 2,
                             y: (leftPoint.y + rightPoint.y) / 2)
        } else {
            centre = nil
        }
        return CameraDebugSnapshot(
            selectedEye: leftEye ? leftPoint : rightPoint,
            otherEye: leftEye ? rightPoint : leftPoint,
            eyeCentre: centre,
            gazeTarget: target,
            gazeInsideScreen: inside,
            screenDistance: distance,
            interpupillaryDistance: ipd.isFinite ? ipd : nil,
            isTracked: true
        )
    }

    static func previewImage(frame: ARFrame, orientation: UIInterfaceOrientation) -> UIImage? {
        let image = CIImage(cvPixelBuffer: frame.capturedImage).oriented(
            previewOrientation(for: orientation)
        )
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = min(1, 640 / max(extent.width, extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    private static func normalisedViewPoint(_ point: CGPoint, viewport: CGSize) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite,
              viewport.width > 1, viewport.height > 1 else { return nil }
        return CGPoint(x: point.x / viewport.width, y: point.y / viewport.height)
    }

    private static func previewOrientation(for orientation: UIInterfaceOrientation) -> CGImagePropertyOrientation {
        // The front camera's pixel buffer arrives in the sensor's native
        // landscape orientation, so a portrait preview needs a 90° rotation.
        // The previous mapping was a further 180° out, which is why the preview
        // read upside down.
        switch orientation {
        case .portrait:
            return .leftMirrored
        case .portraitUpsideDown:
            return .rightMirrored
        case .landscapeLeft:
            return .upMirrored
        case .landscapeRight:
            return .downMirrored
        default:
            return .leftMirrored
        }
    }
}
#endif
