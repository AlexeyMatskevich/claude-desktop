# Claude Code, the CLI, at exactly the version this repository's Claude
# Desktop pins.
#
# Each Desktop release embeds the manifest of the Claude Code build it was
# shipped with, and Code mode downloads that build. sources.json next to this
# file is derived from it by scripts/update-claude-code.sh, with the hashes
# taken from Anthropic's PGP-signed release manifest for that version, so the
# terminal and the app run the same Claude Code.
#
# The binary is a Bun single-file executable: the JavaScript is appended to the
# runtime, which is why it must not be stripped. Unlike the app's own download
# it is patched against nixpkgs, so it needs no FHS environment.
{
  lib,
  stdenvNoCC,
  fetchurl,
  makeShellWrapper,
  autoPatchelfHook,
  zstd,
  alsa-lib,
  procps,
  ripgrep,
  bubblewrap,
  socat,
  versionCheckHook,
  writableTmpDirAsHomeHook,
  sources ? lib.importJSON ./sources.json,
}:

let
  stdenv = stdenvNoCC;
  source =
    sources.sources.${stdenv.hostPlatform.system}
      or (throw "claude-code is packaged here for x86_64-linux and aarch64-linux only, not ${stdenv.hostPlatform.system}");
in
stdenv.mkDerivation (finalAttrs: {
  pname = "claude-code";
  inherit (sources) version;

  src = fetchurl {
    inherit (source) url hash;
  };

  dontUnpack = true;
  dontBuild = true;
  # Stripping drops the appended JavaScript, leaving a bare Bun runtime.
  dontStrip = true;

  nativeBuildInputs = [
    autoPatchelfHook
    makeShellWrapper
    zstd
  ];

  strictDeps = true;

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/bin"
    unzstd -q "$src" -o "$out/bin/claude"
    chmod 755 "$out/bin/claude"

    # The updater would try to replace a read-only store path; the version
    # moves with this repository instead. Ripgrep comes from nixpkgs rather
    # than the copy the binary unpacks, and certificates from the system store.
    wrapProgram "$out/bin/claude" \
      --set DISABLE_AUTOUPDATER 1 \
      --set DISABLE_INSTALLATION_CHECKS 1 \
      --set USE_BUILTIN_RIPGREP 0 \
      --set-default CLAUDE_CODE_CERT_STORE system \
      ${
        # libasound is dlopened. It cannot go into the RUNPATH instead:
        # rewriting the dynamic section of a Bun executable moves the
        # JavaScript appended to it, and the binary starts as bare Bun. The
        # cost is that every process Claude Code starts inherits this; see
        # nix/fhs.nix for why the Desktop wrapper drops it.
        "--prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath [ alsa-lib ]}"
      } \
      --prefix PATH : ${
        lib.makeBinPath [
          # tree-kill needs ps.
          procps
          ripgrep
          # The Bash tool's sandbox on Linux.
          bubblewrap
          socat
        ]
      }

    runHook postInstall
  '';

  doInstallCheck = true;
  nativeInstallCheckInputs = [
    writableTmpDirAsHomeHook
    versionCheckHook
  ];
  versionCheckKeepEnvironment = [ "HOME" ];
  versionCheckProgramArg = "--version";

  passthru = {
    inherit (sources) desktopVersion;
    updateScript = ../scripts/update-claude-code.sh;
  };

  meta = {
    description = "Claude Code CLI, at the version Claude Desktop pins";
    homepage = "https://code.claude.com";
    downloadPage = "https://code.claude.com/docs/en/setup";
    changelog = "https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md";
    license = {
      fullName = "Anthropic Commercial Terms of Service";
      url = "https://www.anthropic.com/legal/commercial-terms";
      free = false;
      redistributable = false;
    };
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "claude";
  };
})
