#!/bin/bash
# Generic open-source unsigned tvOS build helper. No private signing scripts or identities.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work="$here/native-work"
[[ -f "$work/tvos/libtdjson.dylib" ]] || { echo 'BLOCKED: run build-native-tvos.sh first to compile libtdjson.dylib'; exit 2; }
rm -rf "$work/native-app"
mkdir -p "$work/native-app/Sources" "$work/native-app/ChatCinema.xcodeproj"
python3 - "$repo" "$work" <<'PYEOF'
from pathlib import Path
import shutil, sys
repo, work = map(Path, sys.argv[1:])
stage = work / 'native-app'
parts = [repo / 'NativeClient' / n for n in [
    'TelegramSession.swift', 'TDLibTransport.swift', 'NativeVideoCatalog.swift',
    'NativeMediaPresentation.swift', 'NativeRangeReader.swift', 'NativeThumbnailLoader.swift',
    'NativeCacheMaintenance.swift', 'NativeHiddenVideos.swift', 'NativeHTTPRange.swift',
    'NativeMediaSource.swift', 'NativeAccountStore.swift', 'NativeLoopbackCheck.swift',
    'NativeClientController.swift', 'WorldPulseCore.swift', 'WorldPulseView.swift', 'NativeApp.swift'
]]
def _strip_imports(txt):
    return '\n'.join(ln for ln in txt.splitlines() if not ln.startswith('import '))
all_texts = [(repo / 'NativeClient/InfuseLink.swift').read_text()] + [p.read_text() for p in parts]
imports = sorted({ln.strip() for txt in all_texts for ln in txt.splitlines() if ln.startswith('import ')})
(stage / 'Sources/ChatCinema.swift').write_text('\n'.join(imports) + '\n' + '\n'.join(_strip_imports(t) for t in all_texts))
shutil.copytree(repo / 'Assets.xcassets', stage / 'Assets.xcassets')
shutil.copytree(repo / 'TopShelf', stage / 'TopShelf')
shutil.copytree(repo / 'NativeClient/CTDJSON', stage / 'CTDJSON')
shutil.copy2(work / 'tvos/libtdjson.dylib', stage / 'libtdjson.dylib')
shutil.copy2(repo / 'Probe-Info.plist', stage / 'Probe-Info.plist')
shutil.copy2(repo / 'ChatCinema.xcodeproj/project.pbxproj', stage / 'ChatCinema.xcodeproj/project.pbxproj')
PYEOF
swift "$repo/scripts/generate_synthetic.swift" "$work/native-app/synthetic.mp4"
xcodebuild -project "$work/native-app/ChatCinema.xcodeproj" -scheme ChatCinema \
  -configuration Release -sdk appletvos -destination 'generic/platform=tvOS' \
  -derivedDataPath "$work/native-derived" CODE_SIGNING_ALLOWED=NO build
app="$work/native-derived/Build/Products/Release-appletvos/ChatCinema.app"
for tex in earth_diffuse_night_4k.jpg earth_specular_4k.jpg earth_night_lights_4k.jpg; do
  cp -f "$repo/NativeClient/Resources/$tex" "$app/$tex"
done
cp -f "$repo/NativeClient/Resources/earth_textures_manifest.json" "$app/earth_textures_manifest.json"
echo "OSS_BUILD_OK: $app"
