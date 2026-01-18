{
  description = "Jellyfin MPV SyncPlay client";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      devShells = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            buildInputs = with pkgs; [
              mpv
              curl
              jq
              websocat
              socat
            ];

            shellHook = ''
              export JELLYFIN_URL="https://jellyfin.eiko.blue"
              export JELLYFIN_USER="Nova"
              export JELLYFIN_PASS="1234five"

              # Auto-join a SyncPlay group on start (get ID from: ./jellyfin-mpv.sh groups)
              # export SYNCPLAY_GROUP="8b6c172a"

              # Resolution: original, auto (adaptive HLS), 4k, 1080p, 720p, 480p, 360p
              export RESOLUTION="original"
              # Set to "auto" for adaptive quality that adjusts based on network:
              # export RESOLUTION="auto"

              # Subtitles: auto, off, or language code (eng, jpn, etc)
              export SUBTITLE_MODE="auto"

              echo "Jellyfin MPV SyncPlay client"
              echo "Server: $JELLYFIN_URL | Resolution: $RESOLUTION | Subs: $SUBTITLE_MODE"
              echo ""
              echo "Launch options:"
              echo "  ./jellyfin-mpv-gui.sh          GUI mode (mpv with overlay browser)"
              echo "  ./jellyfin-mpv.sh              CLI mode (terminal browser)"
              echo ""
              echo "GUI controls: b=browse, ↑↓=nav, Enter=select, s=search, g=groups, r=resume, Esc=close"
              echo "CLI commands: join <id>, groups, search <query>, streams <id>"
              echo ""

              # Auto-login if needed
              if [[ ! -f "''${XDG_CONFIG_HOME:-$HOME/.config}/jellyfin-mpv/token" ]]; then
                echo "First run - authenticating..."
                ./jellyfin-mpv.sh login
              fi
            '';
          };
        });
    };
}
