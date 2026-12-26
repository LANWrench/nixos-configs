{
  description = "Multi-host modular NixOS configuration with shared base";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-stable.url = "github:nixos/nixpkgs/nixos-26.11";

    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    stylix = {
      url = "github:danth/stylix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-wsl = {
      url = "github:nix-community/NixOS-WSL";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Numtide's AI-tools flake; used here for Claude Desktop (official Linux
    # beta, repackaged from Anthropic's .deb; bumped daily). Drop this once
    # nixpkgs has claude-desktop (NixOS/nixpkgs#587988). No nixpkgs follows:
    # newer Python packages in ours broke hermes-desktop (2026-12-25).
    llm-agents = {
      url = "github:numtide/llm-agents.nix";
    };
  };

  outputs =
    inputs:
    let
      mkHost = import ./lib/mkhost.nix { inherit inputs; };
    in
    {
      nixosConfigurations = {
        nixos-desktop = mkHost { hostname = "nixos-desktop"; };
        wsl-work = mkHost { hostname = "wsl-work"; };
        # Add new hosts as one line each, e.g.:
        # laptop = mkHost { hostname = "laptop"; };
      };
    };
}
