#!/bin/zsh
set -eu
cd -- "${0:A:h:h}"

if [[ -L .build ]]; then
    echo "请使用本项目内的测试目录" >&2
    exit 1
fi
mkdir -p .build
if [[ -n "$(find .build -type l -print -quit)" ]]; then
    echo "请先检查测试目录中的符号链接" >&2
    exit 1
fi

export TMPDIR="$PWD/.build"
zstd_prefix=${ZSTD_PREFIX:-$(brew --prefix zstd)}
swiftc -target "$(uname -m)-apple-macosx14.0" -module-cache-path "$PWD/.build/modules" \
    -import-objc-header src/ZstdBridge.h -Xcc "-I$zstd_prefix/include" -Xlinker "$zstd_prefix/lib/libzstd.a" \
    src/Sessions.swift src/Attention.swift src/Quota.swift src/Pace.swift \
    src/ResetForecast.swift src/ResetEvents.swift src/Usage.swift src/HistoryStore.swift \
    src/Cost.swift src/Position.swift src/QuotaViews.swift src/Widget.swift \
    tests/Tests.swift tests/HistoryTests.swift -o .build/tests
exec .build/tests
