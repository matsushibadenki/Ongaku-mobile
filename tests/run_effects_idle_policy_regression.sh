#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
idle_dir=$(mktemp -d /private/tmp/OngakuEffectsIdle.XXXXXX)
trap 'rm -rf "$idle_dir"' EXIT
python3 - "$idle_dir/Fixture.swift" <<'PY'
from pathlib import Path
import sys
s=Path('audio/AudioPlayerViewModel.swift').read_text()
a=s.index('    var canPrepareEffectsWhileIdle:');b=s.index('\n    }',a)+6
names=['isPlaying','isProcessing','isPlaybackStarting','isInitialLibraryLoading','isLibraryBootstrapInProgress','isScanningLocalLibrary','isRequestingSystemLibraryAccess','isRequestingAppleMusicAccess','isChangingUpsamplingMode','isEffectProcessing','isSpatialProcessing','isPreparingLocalPlayback','isPreparingSystemAsset']
text='import Foundation\n@MainActor final class IdleFixture {\n enum Source {case local,system}\n var playbackSource:Source = .local\n var isApplicationActive=true\n var hasInitializedHiResPlaybackEngine=false\n var engineReads=0\n final class Engine {var isPlaying=false}\n let engine=Engine()\n var hiResPlaybackEngine:Engine {engineReads+=1;return engine}\n'
text+='\n'.join(' var '+n+'=false' for n in names)+'\n'+s[a:b]+'\n}\n'
Path(sys.argv[1]).write_text(text)
view=Path('audio/ContentView.swift').read_text()
assert 'canPrewarmNow: { player.canPrepareEffectsWhileIdle }' in view
assert 'initiallyActive: isPresented' in view and '.onDisappear { updates.setActive(false) }' in view
for getter in ['signalDiagnosticsSummary','automaticDSPSummary']:
 x=s.index('    var '+getter+':');y=s.index('\n    }',x)
 assert s[x:y].index('guard hasInitializedHiResPlaybackEngine')<s[x:y].index('hiResPlaybackEngine.')
PY
swiftc -parse-as-library -O -module-cache-path "$idle_dir/cache" "$idle_dir/Fixture.swift" audio/CoalescedViewUpdates.swift tests/EffectsIdlePolicyRegression.swift -o "$idle_dir/check"
"$idle_dir/check"
