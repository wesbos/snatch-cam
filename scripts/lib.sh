# Shared by the test scripts. Source it: . "$(dirname "$0")/lib.sh"

# The built CLI: release if there is one, else debug.
find_snatch() {
  local here; here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  for b in "$here/../.build/release/snatch" "$here/../.build/debug/snatch"; do
    if [ -x "$b" ]; then echo "$b"; return 0; fi
  done
  echo "no snatch binary: run 'swift build -c release' (or 'swift build') first" >&2
  return 1
}

# Removes a previous test take so the folder can be reused. Refuses anything that is not plainly a take folder:
# it must hold a take.json, and nothing but the files a take is made of.
remove_old_take() {
  local dir="$1"
  [ -e "$dir" ] || return 0
  if [ ! -d "$dir" ] || [ -L "$dir" ]; then echo "refusing to delete $dir: not a folder" >&2; return 1; fi
  if [ ! -f "$dir/take.json" ]; then echo "refusing to delete $dir: it has no take.json, so it is not a take" >&2; return 1; fi
  local other
  other=$(find "$dir" -mindepth 1 ! -name '*.mov' ! -name '*.wav' ! -name '*.json' ! -name '*.srt' ! -name '*.md' ! -name '*.txt' ! -name '.DS_Store' | head -1)
  if [ -n "$other" ]; then echo "refusing to delete $dir: it holds more than a take ($other)" >&2; return 1; fi
  rm -rf -- "$dir"
}

# Usage text for scripts that take: DIR … -- [snatch record options]
require_separator() {
  if [ "${1:-}" != "--" ]; then echo "expected -- before the snatch record options (got '${1:-nothing}')" >&2; return 1; fi
}
