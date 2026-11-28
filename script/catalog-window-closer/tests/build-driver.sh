#!/bin/bash
# Link the same debug modules that SwiftPM built for the app.
set -euo pipefail
build="${1:?SwiftPM debug bin directory required}"
driver="${2:?Output executable path required}"
swiftc -parse-as-library -module-cache-path "$build/ModuleCache" -I "$build/Modules" "$(dirname "$0")/driver.swift" \
  "$build"/Harbor.build/*.swift.o "$build"/HarborCore.build/*.swift.o -o "$driver"
