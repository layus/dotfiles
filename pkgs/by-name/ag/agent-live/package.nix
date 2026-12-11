{ lib
, stdenvNoCC
, fetchFromGitHub
, makeWrapper
, python3
, zsh
, shfmt
,
}:

stdenvNoCC.mkDerivation {
  pname = "agent-live";
  version = "0-unstable-2026-12-11";

  src = fetchFromGitHub {
    owner = "layus";
    repo = "agent-live";
    rev = "1be7eadb0168373e711f9bc120be017a0295aaed";
    hash = "sha256-PJgJ4SlLwhZq3fM7yDUPgZIpIwLXDuFegyu5Te68CMQ=";
  };

  nativeBuildInputs = [ makeWrapper ];
  # Interpreters for patchShebangs: hook is Python, shim is zsh.
  buildInputs = [ python3 zsh ];

  # hook, shim and prelude.zsh find each other through the hook's real path,
  # so they stay together in share/agent-live; bin/ only holds entry points.
  installPhase = ''
    runHook preInstall
    install -Dm755 -t $out/share/agent-live hook shim follow
    install -Dm644 -t $out/share/agent-live prelude.zsh
    makeWrapper $out/share/agent-live/hook $out/bin/agent-live-hook \
      --prefix PATH : ${lib.makeBinPath [ shfmt ]}
    ln -s $out/share/agent-live/follow $out/bin/agent-live-follow
    runHook postInstall
  '';

  meta = {
    description = "Watch the full, live output of a Claude Code agent's Bash commands";
    homepage = "https://github.com/layus/agent-live";
    license = lib.licenses.mit;
    platforms = lib.platforms.unix;
    mainProgram = "agent-live-follow";
  };
}
