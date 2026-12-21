import Foundation

@main
struct OnboardingStateCheck {
    @MainActor
    static func main() throws {
        let suite = "noway.onboarding.check.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let flow = NowayOnboardingStore(defaults: defaults)
        let clip = URL(fileURLWithPath: "/tutorial/first-memory.mov")
        let other = URL(fileURLWithPath: "/tutorial/other-memory.mov")
        let job = "tutorial-job"
        func resumed() -> NowayOnboardingStore { NowayOnboardingStore(defaults: defaults) }

        precondition(flow.step == .introduction && flow.isActive && flow.usesPanorama)
        flow.captured(clip)
        precondition(flow.clipName == nil, "Early captures must not bypass instructions")
        flow.submitted(clip: clip, jobID: job)
        precondition(flow.step == .introduction, "Unrelated job events must not advance the introduction")
        flow.begin()
        flow.begin()
        precondition(flow.step == .camera && resumed().step == .camera)
        flow.captured(clip)
        precondition(flow.step == .camera, "A decoded scene is required before instructions advance")
        flow.scenePresented()
        flow.scenePresented()
        precondition(flow.step == .capture && resumed().step == .capture)
        precondition(NowayOnboardingStore.Step.allCases.map(\.progress) == [1, 2, 2, 3, 3])
        flow.captured(clip)
        precondition(flow.step == .placement && !flow.usesPanorama && flow.isActive)
        precondition(flow.clipName == clip.lastPathComponent && resumed().clipName == flow.clipName)
        precondition(resumed().step == .placement && resumed().isTutorialClip(clip))
        precondition(!flow.isTutorialClip(other))
        flow.captured(other)
        precondition(flow.clipName == clip.lastPathComponent, "A later capture must not replace the tutorial clip")
        flow.submitted(clip: other, jobID: "wrong-job")
        flow.submitted(clip: clip, jobID: "")
        precondition(resumed().isTutorialClip(clip))
        flow.scenePresented()
        precondition(flow.step == .placement && flow.jobID == nil, "Only the tutorial clip submission may start processing")
        flow.submitted(clip: clip, jobID: job)
        precondition(flow.step == .completed && !flow.isActive && !flow.usesPanorama)
        precondition(resumed().step == .completed && resumed().jobID == job)
        precondition(flow.showsProcessingHint && flow.awaitsResultHint)
        flow.dismissProcessingHint()
        precondition(!flow.showsProcessingHint && flow.awaitsResultHint && !flow.isActive)
        flow.dismissResultHint()
        precondition(!flow.awaitsResultHint && !flow.isActive)
        precondition(!flow.isTutorialClip(clip), "A submitted clip must not be submitted twice through onboarding")
        flow.submitted(clip: clip, jobID: "replacement")
        flow.captured(other)
        precondition(flow.step == .completed && flow.jobID == job, "Unrelated work must not complete or replace the tutorial job")
        precondition(resumed().step == .completed && !resumed().isActive)
        let completed = resumed()
        completed.scenePresented()
        completed.captured(other)
        completed.submitted(clip: other, jobID: "other")
        precondition(completed.step == .completed)
        completed.restart()
        precondition(completed.step == .introduction && completed.clipName == nil && completed.jobID == nil)
        precondition(resumed().clipName == nil && resumed().jobID == nil)
        precondition(defaults.object(forKey: NowayOnboardingStore.checkpointKey + ".clip") == nil)
        precondition(defaults.object(forKey: NowayOnboardingStore.checkpointKey + ".job") == nil)
        // Widget camera entry may show the introduction inside the recorder.
        completed.scenePresented()
        precondition(completed.step == .capture, "Decoded direct camera entry begins the guided scene")
        for oldValue in ["look", "explore"] {
            defaults.set(oldValue, forKey: NowayOnboardingStore.checkpointKey)
            let restored = resumed()
            precondition(restored.step == .camera)
            restored.scenePresented()
            precondition(restored.step == .capture)
        }
        for oldValue in ["skipped", "unknown-future-step"] {
            defaults.set(oldValue, forKey: NowayOnboardingStore.checkpointKey)
            precondition(resumed().step == .introduction, "Unsupported checkpoints restart the required tutorial")
        }
        defaults.removeObject(forKey: NowayOnboardingStore.checkpointKey + ".clip")
        defaults.removeObject(forKey: NowayOnboardingStore.checkpointKey + ".job")
        defaults.set("placement", forKey: NowayOnboardingStore.checkpointKey)
        precondition(resumed().step == .capture, "Missing saved clip metadata returns to capture")
        defaults.set("processing", forKey: NowayOnboardingStore.checkpointKey)
        precondition(resumed().step == .capture, "Missing clip and job return to capture")
        defaults.set("processing", forKey: NowayOnboardingStore.checkpointKey)
        defaults.set(clip.lastPathComponent, forKey: NowayOnboardingStore.checkpointKey + ".clip")
        precondition(resumed().step == .placement, "Missing job with a saved clip returns to placement")
        defaults.set("processing", forKey: NowayOnboardingStore.checkpointKey)
        defaults.set(job, forKey: NowayOnboardingStore.checkpointKey + ".job")
        precondition(resumed().step == .completed, "Previously submitted takes finish the tour")
        completed.restart()
        completed.setDisabled(true)
        precondition(resumed().isActive == false && resumed().isDisabled)
        completed.setDisabled(false)
        precondition(resumed().isActive, "Turning the toggle off must resume onboarding")
        print("Onboarding state checks passed")
    }
}
