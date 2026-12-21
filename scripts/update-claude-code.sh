#!/usr/bin/env bash
#
# Regenerate claude-code/sources.json for the Claude Desktop pinned in
# sources.json. Run after scripts/update.sh.
#
# The Claude Code packaged here is the one Desktop itself ships with, not
# whatever is newest, so the version comes out of the Desktop release and only
# the hashes come from Claude Code's own release server. Nothing is taken on
# trust from an unauthenticated fetch:
#
#   sources.json                         (hash from Anthropic's signed apt index)
#     -> claude-desktop_*.deb            (downloaded, checked against that hash)
#          -> app.asar                   (embedded Claude Code manifest: version,
#                                         per-platform checksums, and baseUrl)
#   anthropic-archive-keyring.asc        (same key, fingerprint asserted below)
#     -> <baseUrl>/<version>/manifest.zst.json (detached PGP signature, verified)
#          -> linux-{x64,arm64} checksum (must equal the embedded one, recorded)
#
# The Claude Code binaries themselves are never downloaded here; Nix fetches
# them at build time and checks them against the recorded, signed hashes.
#
set -euo pipefail

# Anthropic Claude Code Release Signing <security@anthropic.com>. The same key
# signs the apt repository, so one keyring serves both scripts.
readonly KEY_FINGERPRINT="31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"

# Claude Code platform -> Nix system. The glibc builds, not the musl ones.
readonly PLATFORMS=("linux-x64:x86_64-linux" "linux-arm64:aarch64-linux")

# Whose .deb to read the pin from. Both architectures of a Desktop release
# pin the same Claude Code, which the flake check confirms on each.
readonly DESKTOP_SYSTEM="x86_64-linux"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly ROOT
readonly KEYRING_ASC="$ROOT/anthropic-archive-keyring.asc"
readonly DESKTOP_SOURCES="$ROOT/sources.json"
readonly SOURCES_JSON="$ROOT/claude-code/sources.json"
readonly PIN_SCRIPT="$ROOT/scripts/claude-code-pin.sh"

log() { printf '\033[0;32m==>\033[0m %s\n' "$*" >&2; }
die() { printf '\033[0;31merror:\033[0m %s\n' "$*" >&2; exit 1; }

require_tools() {
  local missing=()
  for tool in asar curl dpkg-deb gpg gpgv grep jq nix sha256sum tar; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  [ ${#missing[@]} -eq 0 ] || die "missing required tools: ${missing[*]} (try: nix develop)"
}

fetch() {
  curl --fail --silent --show-error --location --retry 3 --retry-delay 2 --max-time 600 "$@"
}

assert_pinned_key() {
  local fpr
  fpr="$(gpg --show-keys --with-colons "$KEYRING_ASC" | awk -F: '$1=="fpr" {print $10; exit}')"
  [ "$fpr" = "$KEY_FINGERPRINT" ] ||
    die "keyring fingerprint is $fpr, expected $KEY_FINGERPRINT"
  log "signing key $KEY_FINGERPRINT"
}

main() {
  local check_only=false force=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --check) check_only=true; shift ;;
      --force) force=true; shift ;;
      --help)
        cat <<'USAGE'
Usage: scripts/update-claude-code.sh [--check] [--force]

Rewrites claude-code/sources.json for the Claude Code that the Claude Desktop
in sources.json pins.

  --check   Report whether claude-code/sources.json is behind sources.json
            and exit non-zero if it is, without writing anything.
  --force   Rewrite it even when it already names the pinned Desktop, so its
            contents can be compared against the signed sources.
USAGE
        exit 0 ;;
      *) die "unknown argument: $1" ;;
    esac
  done

  require_tools

  local desktop_version current_desktop
  desktop_version="$(jq -r .version "$DESKTOP_SOURCES")"
  current_desktop="$(jq -r '.desktopVersion // "none"' "$SOURCES_JSON" 2>/dev/null || echo none)"
  log "claude-desktop $desktop_version, claude-code/sources.json follows $current_desktop"

  if [ "$current_desktop" = "$desktop_version" ] && [ "$force" = false ]; then
    log "already up to date"
    exit 0
  fi

  if [ "$check_only" = true ]; then
    log "update needed: claude-code/sources.json follows $current_desktop, not $desktop_version"
    exit 1
  fi

  assert_pinned_key

  local workdir
  workdir="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap "rm -rf '$workdir'" EXIT

  gpg --dearmor <"$KEYRING_ASC" >"$workdir/keyring.gpg"

  # The .deb, checked against the hash sources.json took from the signed index.
  local deb_url deb_sri deb_sha actual_sha
  deb_url="$(jq -r --arg s "$DESKTOP_SYSTEM" '.sources[$s].url' "$DESKTOP_SOURCES")"
  deb_sri="$(jq -r --arg s "$DESKTOP_SYSTEM" '.sources[$s].hash' "$DESKTOP_SOURCES")"
  deb_sha="$(nix hash convert --hash-algo sha256 --to base16 "$deb_sri")"

  log "fetching $deb_url"
  fetch --output "$workdir/desktop.deb" "$deb_url"
  actual_sha="$(sha256sum "$workdir/desktop.deb" | cut -d' ' -f1)"
  [ "$actual_sha" = "$deb_sha" ] ||
    die "claude-desktop .deb hash mismatch: got $actual_sha, sources.json pins $deb_sha"
  log "claude-desktop .deb matches sources.json"

  mkdir "$workdir/deb"
  dpkg-deb --fsys-tarfile "$workdir/desktop.deb" |
    tar --extract --no-same-permissions --no-same-owner --directory "$workdir/deb" \
      ./usr/lib/claude-desktop/resources

  # Everything is fetched from the baseUrl the pin names, as Desktop does. It
  # is not always the root of the release tree: a pinned release candidate is
  # under rc/<commit>, and need not have been promoted to the root.
  local pin version release_url
  pin="$("$PIN_SCRIPT" "$workdir/deb/usr/lib/claude-desktop/resources/app.asar")"
  version="$(jq -r .version <<<"$pin")"
  release_url="$(jq -r .baseUrl <<<"$pin")/$version"
  log "claude-desktop $desktop_version pins claude-code $version at $release_url"

  # Claude Code's own signed manifest for that version.
  log "fetching $release_url/manifest.zst.json"
  fetch --output "$workdir/manifest.json" "$release_url/manifest.zst.json"
  fetch --output "$workdir/manifest.json.sig" "$release_url/manifest.zst.json.sig"

  # The status lines, not the human-readable ones, which are translated. The
  # last field of VALIDSIG is the primary key's fingerprint.
  local status
  status="$(gpgv --status-fd 1 --keyring "$workdir/keyring.gpg" \
    "$workdir/manifest.json.sig" "$workdir/manifest.json" 2>/dev/null)" ||
    die "manifest for claude-code $version does not verify against the pinned key"
  awk -v fpr="$KEY_FINGERPRINT" '$1 == "[GNUPG:]" && $2 == "VALIDSIG" && $NF == fpr {ok = 1} END {exit !ok}' <<<"$status" ||
    die "manifest for claude-code $version is not signed by $KEY_FINGERPRINT"
  log "manifest signature verified"

  local signed_version
  signed_version="$(jq -r .version "$workdir/manifest.json")"
  [ "$signed_version" = "$version" ] ||
    die "signed manifest at $release_url names version $signed_version"

  local json entry platform system binary checksum embedded size
  json="$(jq -n \
    --arg version "$version" \
    --arg desktopVersion "$desktop_version" \
    --arg commit "$(jq -r '.commit // ""' "$workdir/manifest.json")" \
    '{version: $version, desktopVersion: $desktopVersion, commit: $commit, sources: {}}')"

  for entry in "${PLATFORMS[@]}"; do
    platform="${entry%%:*}"
    system="${entry##*:}"

    binary="$(jq -r --arg p "$platform" '.platforms[$p].binary // empty' "$workdir/manifest.json")"
    checksum="$(jq -r --arg p "$platform" '.platforms[$p].checksum // empty' "$workdir/manifest.json")"
    size="$(jq -r --arg p "$platform" '.platforms[$p].size // empty' "$workdir/manifest.json")"
    embedded="$(jq -r --arg p "$platform" '.manifest.platforms[$p].checksum // empty' <<<"$pin")"

    [ -n "$binary" ] && [ -n "$checksum" ] && [ -n "$size" ] ||
      die "signed manifest has no complete entry for $platform"
    [[ "$checksum" =~ ^[0-9a-f]{64}$ ]] ||
      die "signed manifest's $platform checksum is not a SHA256: $checksum"
    [ "$checksum" = "$embedded" ] ||
      die "$platform: signed manifest says $checksum, claude-desktop $desktop_version embeds ${embedded:-nothing}"

    json="$(jq \
      --arg system "$system" \
      --arg platform "$platform" \
      --arg url "$release_url/$platform/$binary" \
      --arg hash "$(nix hash convert --hash-algo sha256 --to sri "$checksum")" \
      --argjson size "$size" \
      '.sources[$system] = {platform: $platform, url: $url, hash: $hash, size: $size}' \
      <<<"$json")"

    log "$platform: $checksum (signed, and embedded in claude-desktop)"
  done

  printf '%s\n' "$json" >"$SOURCES_JSON"
  log "wrote $SOURCES_JSON at claude-code $version"
}

main "$@"
