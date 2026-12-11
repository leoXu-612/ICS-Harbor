#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out=${1:-../../Sources/Harbor/Resources/steam-library-prewarm.exe}
bin=${LLVM_BIN:-/opt/homebrew/opt/llvm/bin}
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT
for dll in kernel32 user32 ole32 oleacc oleaut32; do
  { echo "LIBRARY $dll.dll"; echo EXPORTS; sed -n "s/^API($dll,[^,]*,\([^,]*\),.*/\1/p" prewarm.c; } > "$work/$dll.def"
  "$bin/llvm-dlltool" -m i386:x86-64 -d "$work/$dll.def" -l "$work/$dll.lib"
done
"$bin/clang" --target=x86_64-pc-windows-msvc -ffreestanding -fno-stack-protector \
  -Os -Wall -Wextra -Werror -c prewarm.c -o "$work/main.obj"
"${LLD_LINK:-lld-link}" /entry:entry /subsystem:windows /machine:x64 /nodefaultlib \
  /timestamp:0 /opt:ref "/out:$out" "$work/main.obj" "$work/"*.lib
