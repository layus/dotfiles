{ lib
, python3Packages
, callPackage
,
}:

python3Packages.buildPythonApplication {
  pname = "user-sleep-listener";
  version = "0.0.1";
  pyproject = false;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./user_sleep_listener.py
      ./test_user_sleep_listener.py
    ];
  };

  dependencies = [ python3Packages.dbus-fast ];

  installPhase = ''
    runHook preInstall
    install -Dm755 user_sleep_listener.py "$out/bin/user-sleep-listener"
    runHook postInstall
  '';

  nativeCheckInputs = with python3Packages; [
    mypy
    pytest
    pytest-asyncio
  ];

  checkPhase = ''
    runHook preCheck
    mypy --strict user_sleep_listener.py test_user_sleep_listener.py
    pytest --asyncio-mode=auto -p no:cacheprovider
    runHook postCheck
  '';

  # Suspends a real virtual machine. It takes minutes, so it is not part of the
  # build. To run it, from the root of the flake:
  #
  #   nix build -L .#nixosConfigurations.uberwald.pkgs.user-sleep-listener.tests.vm
  passthru.tests.vm = callPackage ./vm-test.nix { };

  meta = {
    description = "Mirror the system's sleep state into systemd user targets";
    maintainers = with lib.maintainers; [ layus ];
    mainProgram = "user-sleep-listener";
    platforms = lib.platforms.linux;
  };
}
