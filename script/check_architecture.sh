#!/bin/bash
# Check the active macOS imports of every HarborCore Swift file with the compiler.
set -euo pipefail
cd "$(dirname "$0")/.."
sources=()
while IFS= read -r -d '' file; do sources+=("$file"); done < <(find Sources/HarborCore -name '*.swift' -print0)
imports=$(swiftc -frontend -emit-imported-modules -module-name HarborCore "${sources[@]}")
if grep -Ex 'Harbor|SwiftUI|AppKit|CoreGraphics' <<<"$imports"; then
  echo 'HarborCore must leave app UI and native window adapters in Harbor.' >&2
  exit 1
fi
