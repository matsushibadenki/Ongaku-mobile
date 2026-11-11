import SwiftUI
import AVFoundation
import os

nonisolated final class SwitchRenderClock: @unchecked Sendable {
 static let shared=SwitchRenderClock()
 struct State {var last:UInt64=0;var maximum:UInt64=0;var count=0}
 private let lock=OSAllocatedUnfairLock(initialState:State())
 func reset() {lock.withLock{$0=State()}}
 func record() {
  let now=DispatchTime.now().uptimeNanoseconds
  _ = lock.withLockIfAvailable {s in
   if s.last>0 {s.maximum=max(s.maximum,now-s.last)}
   s.last=now;s.count+=1
  }
 }
 func snapshot()->(Int,Double) {lock.withLock{($0.count,Double($0.maximum)/1e6)}}
}
@MainActor enum SwitchUIAudit {
 static var prewarms=0, prewarmMilliseconds=0.0
 static var requested:Double?, appeared:Double?
 static func effectAppeared() {if let request=requested,appeared==nil {appeared=(CACurrentMediaTime()-request)*1000}}
 static func bool(_ vm:AudioPlayerViewModel,_ name:String)->Bool {Mirror(reflecting:vm).children.first{$0.label==name}?.value as? Bool ?? false}
}
@main @MainActor final class EffectsSwitchAuditApp:UIResponder,UIApplicationDelegate {
 func application(_ application:UIApplication,configurationForConnecting session:UISceneSession,options:UIScene.ConnectionOptions)->UISceneConfiguration {
  let c=UISceneConfiguration(name:"Audit",sessionRole:session.role);c.delegateClass=EffectsSwitchAuditScene.self;return c
 }
}
@objc(EffectsSwitchAuditScene) @MainActor final class EffectsSwitchAuditScene:UIResponder,UIWindowSceneDelegate {
 var window:UIWindow?
 func scene(_ scene:UIScene,willConnectTo session:UISceneSession,options:UIScene.ConnectionOptions) {
  guard let scene=scene as? UIWindowScene else{return}
  let w=UIWindow(windowScene:scene);window=w;w.rootViewController=UIViewController();w.makeKeyAndVisible()
  Task{await run()}
 }
 func run() async {
  let report=URL.documentsDirectory.appendingPathComponent("switch-result.json")
  do {
   let cold=ProcessInfo.processInfo.arguments.contains("--cold")
   UserDefaults.standard.set("off",forKey:"selectedEffectPageTab")
   AppearanceSettings.shared.selection = .light
   let f=AVAudioFormat(standardFormatWithSampleRate:44100,channels:2)!
   let pcm=AVAudioPCMBuffer(pcmFormat:f,frameCapacity:44100*30)!
   pcm.frameLength=pcm.frameCapacity
   for c in 0..<2 {for i in 0..<Int(pcm.frameLength) {pcm.floatChannelData![c][i]=Float(sin(Double(i)*0.061))*0.00001}}
   let url=URL.documentsDirectory.appendingPathComponent("quiet.caf")
   do {let file=try AVAudioFile(forWriting:url,settings:f.settings);try file.write(from:pcm)}
   let vm=AudioPlayerViewModel()
   let initialEngine=SwitchUIAudit.bool(vm,"hasInitializedHiResPlaybackEngine")
   _ = vm.signalDiagnosticsSummary;_ = vm.automaticDSPSummary
   precondition(SwitchUIAudit.bool(vm,"hasInitializedHiResPlaybackEngine")==initialEngine)
   let settings=vm.effectSettings
   window!.rootViewController=UIHostingController(rootView:ContentView(player:vm).environment(\.scenePhase,.active))
   window!.rootViewController!.view.layoutIfNeeded()
   if cold {try await Task.sleep(for:.milliseconds(1600))}
   else {
    let deadline=CACurrentMediaTime()+15
    while SwitchUIAudit.prewarms==0 && CACurrentMediaTime()<deadline {try await Task.sleep(for:.milliseconds(20))}
    guard SwitchUIAudit.prewarms==1 else {
                throw NSError(domain:"idle warmup",code:1,userInfo:[NSLocalizedDescriptionKey:"not executed; ready=\(vm.canPrepareEffectsWhileIdle), initialLoading=\(vm.isInitialLibraryLoading), processing=\(vm.isProcessing), playing=\(vm.isPlaying)"])
            }
   }
   precondition(!vm.isPlaying && vm.selectedEffectPageTab == .off && vm.effectSettings==settings)
   precondition(!SwitchUIAudit.bool(vm,"isEffectScreenActive"))
   precondition(SwitchUIAudit.bool(vm,"hasInitializedHiResPlaybackEngine")==initialEngine,"Warmup initialized audio engine")
   let song=SystemSong(id:1,title:"Quiet fixture",artist:"Audit",album:"Audit",artistID:nil,albumID:nil,discNumber:nil,trackNumber:1,duration:30,url:url)
   SwitchRenderClock.shared.reset()
   vm.playSystemQueue([song],startAt:0,title:nil)
   let deadline=CACurrentMediaTime()+20
   while (!vm.isPlaying || vm.lyricsPlaybackTime<0.5) && CACurrentMediaTime()<deadline {try await Task.sleep(for:.milliseconds(20))}
   precondition(vm.isPlaying && vm.lyricsPlaybackTime>0.1,"fixture did not play")
   let engine=Mirror(reflecting:vm).children.first{$0.label?.contains("hiResPlaybackEngine")==true}!.value as! HiResPlaybackEngine
   let warmsBefore=SwitchUIAudit.prewarms
   var rows:[[String:Any]]=[]
   for round in 0..<2 {
    guard UIApplication.shared.applicationState == .active else {throw NSError(domain:"foreground audit",code:1)}
    SwitchRenderClock.shared.reset()
    SwitchUIAudit.appeared=nil
    NotificationCenter.default.post(name:.init("OngakuAuditSelect"),object:round==0 ? "effects" : "effects")
    let presentedDeadline=CACurrentMediaTime()+10
    while SwitchUIAudit.appeared==nil && CACurrentMediaTime()<presentedDeadline {try await Task.sleep(for:.milliseconds(10))}
    precondition(SwitchUIAudit.appeared != nil)
    try await Task.sleep(for:.milliseconds(1600))
    guard UIApplication.shared.applicationState == .active else {throw NSError(domain:"foreground audit",code:2)}
    let sample=SwitchRenderClock.shared.snapshot();let health=engine.pollRenderHealth()
    precondition(sample.0>10 && vm.isPlaying)
    rows.append(["round":round,"requestToAppearMs":SwitchUIAudit.appeared!,"renderCallbacks":sample.0,"maxRenderIntervalMs":sample.1,"gapCount":health.dropoutCount,"maxReportedGapMs":health.maxRenderGapMilliseconds])
    NotificationCenter.default.post(name:.init("OngakuAuditSelect"),object:"nowPlaying")
    try await Task.sleep(for:.milliseconds(300))
   }
   precondition(SwitchUIAudit.prewarms==warmsBefore,"Preparation ran during playback")
   vm.togglePlayback()
   let result:[String:Any] = ["variant":cold ? "cold" : "warm","initialEngine":initialEngine,"prewarmCount":warmsBefore,"prewarmMs":SwitchUIAudit.prewarmMilliseconds,"engineUnchangedDuringPrewarm":true,"modePreserved":true,"rows":rows]
   try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:report)
  } catch {try? String(describing:error).write(to:URL.documentsDirectory.appendingPathComponent("switch-error.txt"),atomically:true,encoding:.utf8)}
 }
}
