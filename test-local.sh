#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk ]; then export SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk; fi
export CLANG_MODULE_CACHE_PATH="$PWD/.build/cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/cache"
swift build --cache-path .build/pkg -c release --product duck-audio-selftest
.build/release/duck-audio-selftest
