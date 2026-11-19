#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d /private/tmp/ongaku-sync-import.XXXXXX)
export SYNC_TEST_ROOT="$work/data"
mkdir -p "$SYNC_TEST_ROOT"
python3 - "$work" <<'PY'
from pathlib import Path
import sys
out=Path(sys.argv[1])
s=Path('audio/DesktopSyncController.swift').read_text().replace('import UIKit\n','')
s=s.replace('FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]', 'URL(fileURLWithPath: ProcessInfo.processInfo.environment["SYNC_TEST_ROOT"]!)')
s=s.replace('manager.temporaryDirectory.appendingPathComponent("OngakuSyncIncoming"', 'URL(fileURLWithPath: ProcessInfo.processInfo.environment["SYNC_TEST_ROOT"]!).appendingPathComponent("OngakuSyncIncoming"')
s+='\nextension DesktopSyncController { var regressionReceipts: [DeviceResourceReceipt] { resourceReceipts } }\n'
(out/'Controller.swift').write_text(s)
PY
swiftc -parse-as-library -swift-version 5 audio/DeviceSyncModels.swift "$work/Controller.swift" tests/SyncImportRegression.swift -o "$work/test"
"$work/test"
