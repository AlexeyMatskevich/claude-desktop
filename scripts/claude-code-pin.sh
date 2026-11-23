#!/usr/bin/env bash
#
# Print the Claude Code build a Claude Desktop app.asar pins, as compact JSON:
#
#   {"version": "2.1.330", "manifest": {"version": ..., "platforms": {...}}, ...}
#
# Desktop embeds the release manifest of the Claude Code it ships with as a
# string literal in its main-process bundle, JSON.parse('{"version":...}'),
# and Code mode downloads and verifies exactly that build. The function around
# it is minified and renamed on every release, so this matches the shape of
# the object instead, and insists on finding exactly one.
#
# Used by scripts/update-claude-code.sh, and by the flake check that holds
# claude-code/sources.json to the app it is packaged next to.
#
set -euo pipefail

die() { printf '\033[0;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ $# -eq 1 ] || die "usage: $0 path/to/app.asar"
readonly ASAR="$1"
[ -f "$ASAR" ] || die "no such file: $ASAR"

for tool in asar grep jq sort; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done

workdir="$(mktemp -d)"
# shellcheck disable=SC2064
trap "rm -rf '$workdir'" EXIT

# Extracting needs app.asar.unpacked beside the archive, which both the .deb
# and the store path have.
asar extract "$ASAR" "$workdir/app"

# A single-quoted JS string around a JSON object whose first two keys are the
# version and the manifest. Release manifests contain no single quotes.
readonly PATTERN="JSON\\.parse\\('\\{\"version\":\"[0-9][^\"]*\",\"manifest\":\\{[^']*'\\)"

mapfile -t found < <(grep -rhoE "$PATTERN" "$workdir/app/.vite" 2>/dev/null | sort -u)

[ ${#found[@]} -gt 0 ] ||
  die "no embedded Claude Code manifest found in $ASAR; the bundle's shape has changed"
[ ${#found[@]} -eq 1 ] ||
  die "${#found[@]} different embedded Claude Code manifests found in $ASAR, expected one"

json="${found[0]#"JSON.parse('"}"
json="${json%"')"}"

jq -ce '
  if (.version | type) == "string"
     and .manifest.version == .version
     and (.manifest.platforms | type) == "object"
  then .
  else error("embedded manifest is malformed or disagrees with its own version")
  end' <<<"$json" ||
  die "embedded Claude Code manifest in $ASAR did not parse"
