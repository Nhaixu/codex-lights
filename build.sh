#!/bin/zsh
set -eu
cd -- "$(dirname "$0")"
if [[ -L .build || -L "Codex Lights.app" ]]; then
    echo "请使用本项目内的构建目录" >&2
    exit 1
fi
mkdir -p .build "Codex Lights.app/Contents/MacOS" "Codex Lights.app/Contents/Helpers" "Codex Lights.app/Contents/Library/LaunchAgents"
if [[ -n "$(find .build 'Codex Lights.app' -type l -print -quit)" ]]; then
    echo "请先检查构建目录中的符号链接" >&2
    exit 1
fi
export TMPDIR="$PWD/.build"
flags=(-target "$(uname -m)-apple-macosx14.0" -module-cache-path "$PWD/.build/modules")
zstd_prefix=${ZSTD_PREFIX:-$(brew --prefix zstd)}
history_flags=(-import-objc-header src/ZstdBridge.h -Xcc "-I$zstd_prefix/include" -Xlinker "$zstd_prefix/lib/libzstd.a")
swiftc "$flags[@]" "$history_flags[@]" -O src/Sessions.swift src/Attention.swift src/Quota.swift src/Pace.swift src/ResetForecast.swift src/ResetEvents.swift src/Usage.swift src/HistoryStore.swift src/Cost.swift src/Position.swift src/QuotaViews.swift src/Widget.swift src/Follow.swift src/App.swift -o .build/CodexLights
swiftc "$flags[@]" -O src/Follow.swift src/Watcher.swift -o .build/CodexLightsWatcher
plutil -lint resources/Info.plist resources/local.personaltool.codex-lights.watcher.plist
cp resources/Info.plist "Codex Lights.app/Contents/Info.plist"
cp .build/CodexLights "Codex Lights.app/Contents/MacOS/CodexLights"
cp .build/CodexLightsWatcher "Codex Lights.app/Contents/Helpers/CodexLightsWatcher"
cp resources/local.personaltool.codex-lights.watcher.plist "Codex Lights.app/Contents/Library/LaunchAgents/"
mkdir -p "Codex Lights.app/Contents/Resources"
cp "$zstd_prefix/LICENSE" "Codex Lights.app/Contents/Resources/zstd-LICENSE.txt"
codesign --force --sign - --identifier local.personaltool.codex-lights.watcher "Codex Lights.app/Contents/Helpers/CodexLightsWatcher"
codesign --force --sign - "Codex Lights.app"
codesign --verify --deep --strict "Codex Lights.app"
echo "已生成 $PWD/Codex Lights.app"
