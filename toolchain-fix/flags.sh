# Sourced by build.sh and test.sh. Command Line Tools 26.x ships both module.modulemap and
# bridging.modulemap defining SwiftBridging, which breaks or hangs every framework import.
# A VFS overlay hides the duplicate without touching system files.
SWIFT_FIX_FLAGS=()
_dup=/Library/Developer/CommandLineTools/usr/include/swift
if [[ -f "$_dup/module.modulemap" && -f "$_dup/bridging.modulemap" ]]; then
  _here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  # Written inside the project, not a shared temp dir another user could tamper with.
  mkdir -p "$_here/../build"
  _out="$_here/../build/overlay.yaml"
  sed "s|@EMPTY@|$_here/empty.modulemap|" "$_here/overlay.yaml.in" > "$_out"
  SWIFT_FIX_FLAGS=(-vfsoverlay "$_out")
fi
