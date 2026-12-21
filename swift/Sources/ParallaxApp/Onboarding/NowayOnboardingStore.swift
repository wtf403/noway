import Foundation
import Observation

/// Checkpoints describe the walkthrough, never a recording or a permission grant.
@MainActor
@Observable
final class NowayOnboardingStore {
    enum Step: String, CaseIterable {
        case introduction, camera, capture, placement, completed

        var isActive: Bool { self != .completed }
        var progress: Int {
            switch self {
            case .introduction: 1
            case .camera, .capture: 2
            case .placement, .completed: 3
            }
        }
    }

    static let shared = NowayOnboardingStore()
    static let checkpointKey = "noway.onboarding.panorama.v1.checkpoint"
    /// Developer setting: skip the guided walkthrough while testing.
    static let disabledKey = "noway.onboarding.disabled"
    private(set) var step: Step
    private(set) var isDisabled: Bool
    private(set) var clipName: String?
    private(set) var jobID: String?
    private(set) var showsProcessingHint = false
    private(set) var awaitsResultHint = false
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isDisabled = defaults.bool(forKey: Self.disabledKey)
        let saved = defaults.string(forKey: Self.checkpointKey) ?? ""
        step = ["look", "explore"].contains(saved) ? .camera : Step(rawValue: saved) ?? .introduction
        clipName = defaults.string(forKey: Self.checkpointKey + ".clip")
        jobID = defaults.string(forKey: Self.checkpointKey + ".job")
        if step == .placement && clipName == nil { step = .capture }
        if saved == "processing" {
            save(jobID?.isEmpty == false ? .completed : (clipName == nil ? .capture : .placement))
        }
    }

    var isActive: Bool { step.isActive && !isDisabled }
    var usesPanorama: Bool {
        [.introduction, .camera, .capture].contains(step)
    }

    func begin() { transition(from: .introduction, to: .camera) }
    func scenePresented() {
        if step == .introduction { begin() }
        transition(from: .camera, to: .capture)
    }
    func captured(_ url: URL) {
        guard step == .capture else { return }
        clipName = url.lastPathComponent
        defaults.set(clipName, forKey: Self.checkpointKey + ".clip")
        save(.placement)
    }
    func isTutorialClip(_ url: URL) -> Bool {
        step == .placement && clipName == url.lastPathComponent
    }
    func submitted(clip: URL, jobID: String) {
        guard isTutorialClip(clip), !jobID.isEmpty else { return }
        self.jobID = jobID
        defaults.set(jobID, forKey: Self.checkpointKey + ".job")
        showsProcessingHint = true
        awaitsResultHint = true
        save(.completed)
    }

    func dismissProcessingHint() { showsProcessingHint = false }
    func dismissResultHint() { awaitsResultHint = false }
    func setDisabled(_ disabled: Bool) {
        isDisabled = disabled
        defaults.set(disabled, forKey: Self.disabledKey)
    }
    func restart() {
        showsProcessingHint = false
        awaitsResultHint = false
        clipName = nil
        jobID = nil
        defaults.removeObject(forKey: Self.checkpointKey + ".clip")
        defaults.removeObject(forKey: Self.checkpointKey + ".job")
        save(.introduction)
    }

    private func transition(from expected: Step, to next: Step) {
        guard step == expected else { return }
        save(next)
    }
    private func save(_ next: Step) {
        step = next
        defaults.set(next.rawValue, forKey: Self.checkpointKey)
    }
}
