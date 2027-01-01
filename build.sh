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
history_flags=(-import-objc-header ZstdBridge.h -Xcc "-I$zstd_prefix/include" -Xlinker "$zstd_prefix/lib/libzstd.a")
swiftc "$flags[@]" "$history_flags[@]" -O Sessions.swift Attention.swift Quota.swift Pace.swift ResetForecast.swift ResetEvents.swift Usage.swift HistoryStore.swift Cost.swift Position.swift QuotaViews.swift Widget.swift Follow.swift App.swift -o .build/CodexLights
swiftc "$flags[@]" -O Follow.swift Watcher.swift -o .build/CodexLightsWatcher
plutil -lint Info.plist local.personaltool.codex-lights.watcher.plist
cp Info.plist "Codex Lights.app/Contents/Info.plist"
cp .build/CodexLights "Codex Lights.app/Contents/MacOS/CodexLights"
cp .build/CodexLightsWatcher "Codex Lights.app/Contents/Helpers/CodexLightsWatcher"
cp local.personaltool.codex-lights.watcher.plist "Codex Lights.app/Contents/Library/LaunchAgents/"
mkdir -p "Codex Lights.app/Contents/Resources"
cp "$zstd_prefix/LICENSE" "Codex Lights.app/Contents/Resources/zstd-LICENSE.txt"
codesign --force --sign - --identifier local.personaltool.codex-lights.watcher "Codex Lights.app/Contents/Helpers/CodexLightsWatcher"
codesign --force --sign - "Codex Lights.app"
codesign --verify --deep --strict "Codex Lights.app"
echo "已生成 $PWD/Codex Lights.app"
