# Claude Desktop inside an FHS environment.
#
# The application itself is the store-path build from package.nix: Electron is
# patched against nixpkgs and does not need any of this. What does is the code
# the app fetches at runtime. Code mode downloads Anthropic's own Claude Code
# binary into ~/.config/Claude/claude-code/<version> and execs it, and that
# binary asks for /lib64/ld-linux-x86-64.so.2 (or the aarch64 one). On NixOS
# there is no such loader outside nix-ld, so the session never starts.
#
# Patching the app to run a store-built Claude Code instead would mean editing
# minified JavaScript on every release, and the app pins, downloads, verifies
# and auto-updates that binary on its own schedule. Giving it the FHS it
# expects leaves all of that alone: buildFHSEnv runs the app under bubblewrap
# with its own /usr and loader, and the rest of the system is untouched.
#
# The same /usr carries the two paths Cowork hardcodes, the UEFI firmware and
# virtiofsd, so the NixOS module does not have to create them in the real root.
{
  lib,
  stdenv,
  buildFHSEnv,
  runCommand,
  writeShellScript,
  OVMF,
  claude-desktop-unwrapped,
  withCowork ? true,
}:

let
  unwrapped = claude-desktop-unwrapped;
  appDir = "${unwrapped}/lib/claude-desktop";

  # The app finds the variable store template by replacing CODE with VARS in
  # the firmware path, so both names are linked. Same layout as the module's
  # tmpfiles rules for the non-FHS build.
  firmware =
    if stdenv.hostPlatform.isAarch64 then
      {
        dir = "AAVMF";
        code = "AAVMF_CODE.fd";
        vars = "AAVMF_VARS.fd";
      }
    else
      {
        dir = "OVMF";
        code = "OVMF_CODE_4M.fd";
        vars = "OVMF_VARS_4M.fd";
      };

  # Lands at /usr/share/<dir>/... and /usr/libexec/virtiofsd inside the
  # environment. virtiofsd is the copy Anthropic ships with the app.
  coworkFiles = runCommand "claude-desktop-cowork-fhs-files" { } ''
    mkdir -p "$out/share/${firmware.dir}" "$out/libexec"
    ln -s ${OVMF.firmware} "$out/share/${firmware.dir}/${firmware.code}"
    ln -s ${OVMF.variables} "$out/share/${firmware.dir}/${firmware.vars}"
    ln -s ${appDir}/resources/virtiofsd "$out/libexec/virtiofsd"
  '';
in
buildFHSEnv {
  pname = "claude-desktop";
  inherit (unwrapped) version;

  # buildFHSEnv already brings glibc, libgcc/libstdc++ and coreutils. On top of
  # that, only what the downloaded Claude Code links or runs: zlib and openssl
  # for anything it loads, and the tools it shells out to (ps for tree-kill,
  # rg for search, bwrap and socat for its own sandbox). /usr/bin comes first
  # on PATH inside the environment, so anything listed here shadows the host's
  # copy; the user's own git, nix and the rest still come from the host PATH.
  targetPkgs =
    pkgs:
    with pkgs;
    [
      zlib
      openssl
      procps
      ripgrep
      bubblewrap
      socat
    ]
    ++ lib.optional withCowork coworkFiles;

  # The upstream wrapper: QEMU and the xdg shims on PATH, the Wayland flags.
  #
  # Anything already on LD_LIBRARY_PATH is dropped first. Electron resolves
  # libraries from it before its own RUNPATH, and a terminal is the usual
  # place to inherit one built against another nixpkgs: Claude Code's wrapper
  # exports alsa-lib, so launching the app from a Claude Code session loads a
  # libasound that needs a newer glibc than the app's, and it exits before a
  # window opens. The upstream wrapper then adds the two paths the app needs.
  runScript = writeShellScript "claude-desktop-fhs-run" ''
    unset LD_LIBRARY_PATH
    exec ${unwrapped}/bin/claude-desktop "$@"
  '';

  # Launchers and the claude:// handler must start the environment, not the
  # bare app, or Code mode is back to running without a loader.
  extraInstallCommands = ''
    mkdir -p "$out/share/applications"
    ln -s ${unwrapped}/share/icons "$out/share/icons"
    substitute ${unwrapped}/share/applications/com.anthropic.Claude.desktop \
      "$out/share/applications/com.anthropic.Claude.desktop" \
      --replace-fail "Exec=${unwrapped}/bin/claude-desktop" "Exec=$out/bin/claude-desktop"
  '';

  passthru = {
    inherit unwrapped coworkFiles;
    inherit (unwrapped) qemu-cowork libpipewire url;
  }
  // lib.optionalAttrs (unwrapped ? searchProvider) {
    inherit (unwrapped) searchProvider;
  };

  meta = unwrapped.meta // {
    description = "${unwrapped.meta.description}, run in an FHS environment";
    mainProgram = "claude-desktop";
  };
}
