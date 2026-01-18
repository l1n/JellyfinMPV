{ pkgs ? import <nixpkgs> {} }:

pkgs.mkShell {
  buildInputs = with pkgs; [
    mpv
    curl
    jq
  ];

  shellHook = ''
    echo "Jellyfin MPV environment ready"
    echo "Run: ./jellyfin-mpv.sh"
  '';
}
