import Combine
import Foundation
@main struct EffectsIdlePolicyRegression {
 @MainActor static func main() {
  let f=IdleFixture()
  precondition(f.canPrepareEffectsWhileIdle && f.engineReads==0)
  let flags:[ReferenceWritableKeyPath<IdleFixture,Bool>] = [\.isPlaying,\.isProcessing,\.isPlaybackStarting,\.isInitialLibraryLoading,\.isLibraryBootstrapInProgress,\.isScanningLocalLibrary,\.isRequestingSystemLibraryAccess,\.isRequestingAppleMusicAccess,\.isChangingUpsamplingMode,\.isEffectProcessing,\.isSpatialProcessing,\.isPreparingLocalPlayback,\.isPreparingSystemAsset]
  for flag in flags {f[keyPath:flag]=true;precondition(!f.canPrepareEffectsWhileIdle);f[keyPath:flag]=false}
  f.isApplicationActive=false;precondition(!f.canPrepareEffectsWhileIdle);f.isApplicationActive=true
  f.playbackSource = .system;precondition(!f.canPrepareEffectsWhileIdle);f.playbackSource = .local
  f.hasInitializedHiResPlaybackEngine=true;f.engine.isPlaying=true;precondition(!f.canPrepareEffectsWhileIdle)
  f.engine.isPlaying=false;precondition(f.canPrepareEffectsWhileIdle)
  print("PASS: cold idle excludes all playing/loading/recovery/inactive/system states; no cold engine access")
  let events=PassthroughSubject<Void,Never>()
  let updates=CoalescedViewUpdates(events:[events.eraseToAnyPublisher()],initiallyActive:false)
  var count=0
  let observation=updates.objectWillChange.sink{count+=1}
  func drain() {RunLoop.main.run(until:Date().addingTimeInterval(0.025))}
  for _ in 0..<200 {events.send()};drain();precondition(count==0)
  updates.setActive(true);drain();precondition(count==1)
  for _ in 0..<200 {events.send()};drain();precondition(count==2)
  updates.setActive(false);events.send();drain();precondition(count==2)
  updates.setActive(true);updates.setActive(false);drain();precondition(count==2)
  updates.setActive(true);updates.setActive(false);updates.setActive(true)
  drain();precondition(count==3)
  withExtendedLifetime(observation){}
  print("PASS: hidden controls suppress updates, visible controls batch and catch up, retired activation is ignored")
 }
}
