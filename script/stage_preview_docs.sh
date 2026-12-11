#!/bin/bash
# Both preview formats ship this documentation set and its relative links.
set -euo pipefail
cd "$(dirname "$0")/.."
stage="${1:?Absolute staging directory required}"
mkdir -p "$stage/docs"
cp README.md LICENSE THIRD_PARTY_NOTICES.md "$stage/"
cp docs/{ARCHITECTURE,ARCHITECTURE-DECISIONS,ARCHITECTURE-PROGRESS,PARAMETERS,VALIDATION}.md "$stage/docs/"
