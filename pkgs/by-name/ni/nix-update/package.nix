{ lib
, stdenv
, python3
, makeWrapper
, installShellFiles
, coreutils
, git
, jq
, nix
, hostname
, inotify-tools
, util-linux
, flakeDir ? null
, autoApply ? false
,
}:

stdenv.mkDerivation rec {
  pname = "nix-update";
  version = "0.2.0";

  src = ./.;

  nativeBuildInputs = [ makeWrapper installShellFiles ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall

    install -Dm755 "$src/nix-update.py" "$out/libexec/nix-update.py"
    install -Dm644 "$src/nix_update_lib.py" "$out/libexec/nix_update_lib.py"
    install -Dm644 "$src/nix_update_gc.py" "$out/libexec/nix_update_gc.py"
    makeWrapper ${python3}/bin/python3 "$out/bin/nix-update" \
      --add-flags "$out/libexec/nix-update.py" \
      --prefix PATH : ${lib.makeBinPath [ coreutils git jq nix hostname inotify-tools util-linux ]} \
      ${lib.optionalString (flakeDir != null) "--add-flags '--flake-dir ${flakeDir}'"} \
      ${lib.optionalString autoApply "--set NIX_UPDATE_AUTO_APPLY 1"}

    installShellCompletion --zsh "$src/_nix-update"

    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    PATH=${lib.makeBinPath [ inotify-tools util-linux ]}:$PATH PYTHONDONTWRITEBYTECODE=1 ${python3}/bin/python3 -m unittest discover -v -s "$src"
    runHook postInstallCheck
  '';

  meta = {
    description = "Build and apply NixOS/Home Manager updates from prebuilt results";
    mainProgram = "nix-update";
    platforms = lib.platforms.linux;
  };
}
