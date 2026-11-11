#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${1:?Simulator UUID}" "${2:?Output directory}" "${3:?cold or warm}"
switch_device="$1";switch_out="$2";switch_variant="$3"
switch_root="${SWITCH_BUILD_ROOT:-$(mktemp -d /private/tmp/OngakuEffectsSwitch.XXXXXX)}"
mkdir -p "$switch_out"
if [[ "${SWITCH_SKIP_BUILD:-0}" != 1 ]]; then
python3 - "$switch_root" <<'PY'
from pathlib import Path
import sys,shutil
root=Path(sys.argv[1])
for n in ['audio','Ongaku.xcodeproj']:shutil.copytree(n,root/n,dirs_exist_ok=True)
shutil.copy2('AppInfo.plist',root/'AppInfo.plist')
shutil.copy2('tests/EffectsSwitchPlaybackAuditApp.swift',root/'audio/audioApp.swift')
p=root/'Ongaku.xcodeproj/project.pbxproj';p.write_text(p.read_text().replace('PRODUCT_BUNDLE_IDENTIFIER = littlebuddha.audio;','PRODUCT_BUNDLE_IDENTIFIER = local.ongaku.effects-switch;'))
p=root/'audio/ContentView.swift';s=p.read_text().replace('allowsPrewarming: canWarmEffects &&','allowsPrewarming: !ProcessInfo.processInfo.arguments.contains("--cold") && canWarmEffects &&')
s=s.replace('        .onReceive(player.$errorMessage.removeDuplicates())','''        .onReceive(NotificationCenter.default.publisher(for: .init("OngakuAuditSelect"))) { note in
            if note.object as? String == "effects" { SwitchUIAudit.requested=CACurrentMediaTime();tabSelection.wrappedValue = .effects }
            else { tabSelection.wrappedValue = .nowPlaying }
        }
        .onReceive(player.$errorMessage.removeDuplicates())''')
s=s.replace('.onAppear { updates.setActive(isPresented) }','.onAppear { updates.setActive(isPresented); if isPresented { SwitchUIAudit.effectAppeared() } }')
p.write_text(s)
p=root/'audio/RetainedTabContent.swift';s=p.read_text();a=s.index('        private func preparePage(');b=s.index('{',a)+1
s=s[:b]+'''\n            let auditStart=CACurrentMediaTime()
            defer { SwitchUIAudit.prewarms+=1;SwitchUIAudit.prewarmMilliseconds+=(CACurrentMediaTime()-auditStart)*1000 }
'''+s[b:];p.write_text(s)
# The generated local-file test never needs Music assets or account services.
# Exclude that provider only; keep the ViewModel, audio graph and UI unchanged.
p=root/'audio/SystemMediaLibrary.swift';s=p.read_text();a=s.index('    func currentAccessState()');b=s.index('    func requestAccess()',a)
s=s[:a]+'    func currentAccessState() -> MediaLibraryAccessState { .denied }\n\n'+s[b:]
a=s.index('    func currentCloudServiceAuthorizationStatus()');b=s.index('    func requestCloudServiceAuthorization()',a)
s=s[:a]+'    func currentCloudServiceAuthorizationStatus() -> MusicAuthorization.Status { .denied }\n\n'+s[b:];p.write_text(s)
p=root/'audio/AudioPlayerViewModel.swift';s=p.read_text().replace('        configureLibraryChangeObservers()','        startLocalLibraryMonitoring()',1)
# Device/account-facing metadata is outside this generated-file render test.
for name in ['configureRemoteCommands','updateNowPlayingInfo','forcedWriteNowPlayingPaused','reinforceNowPlayingTransportState']:
 token='func '+name+'(';a=s.index(token);b=s.index('{',a)+1;end=b;depth=1
 while depth:depth+=(s[end]=='{')-(s[end]=='}');end+=1
 s=s[:b]+'\n        // Isolated audit: no Music account / lock-screen registration.\n    }'+s[end:]
p.write_text(s)
p=root/'audio/AudioRenderHealthMonitor.swift';s=p.read_text();a=s.index('    nonisolated func recordRender(');b=s.index('{',a)+1;s=s[:b]+'\n        SwitchRenderClock.shared.record()\n'+s[b:];p.write_text(s)
PY
xcodebuild build -project "$switch_root/Ongaku.xcodeproj" -scheme audio -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath "$switch_root/build" ARCHS=arm64 CODE_SIGNING_ALLOWED=NO INFOPLIST_KEY_UIApplicationSceneManifest_Generation=YES > "$switch_out/build.log" 2>&1
fi
xcrun simctl boot "$switch_device" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$switch_device" -b
xcrun simctl uninstall "$switch_device" local.ongaku.effects-switch >/dev/null 2>&1 || true
xcrun simctl install "$switch_device" "$switch_root/build/Build/Products/Debug-iphonesimulator/audio.app"
xcrun simctl privacy "$switch_device" revoke media-library local.ongaku.effects-switch
switch_data=$(xcrun simctl get_app_container "$switch_device" local.ongaku.effects-switch data)
xcrun simctl launch --terminate-running-process "$switch_device" local.ongaku.effects-switch "--$switch_variant"
for ((i=0;i<90;i++)); do
 if [[ -f "$switch_data/Documents/switch-error.txt" ]];then cat "$switch_data/Documents/switch-error.txt";exit 1;fi
 if [[ -f "$switch_data/Documents/switch-result.json" ]];then cp "$switch_data/Documents/switch-result.json" "$switch_out/$switch_variant.json";cat "$switch_out/$switch_variant.json";echo "$switch_root" > "$switch_out/build-root.txt";exit 0;fi
 sleep 1
done
echo 'FAIL: switch audit timeout' >&2;exit 1
