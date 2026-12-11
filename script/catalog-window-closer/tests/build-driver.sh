#!/bin/bash
# Link the same debug modules that SwiftPM built for the app.
set -euo pipefail
build="${1:?SwiftPM debug bin directory required}"
driver="${2:?Output executable path required}"
# Match the SwiftPM macOS deployment target when importing the debug modules.
swiftc -target "$(uname -m)-apple-macosx14.0" -parse-as-library -module-cache-path "$build/ModuleCache" -I "$build/Modules" "$(dirname "$0")/driver.swift" \
  "$build"/Harbor.build/*.swift.o "$build"/HarborCore.build/*.swift.o -o "$driver"
