{ pkgs, lib, config, inputs, ... }:

let
  pkgs-stable = import inputs.nixpkgs-stable { system = pkgs.stdenv.system; };
in
{
  env = {
    GREET = "Synapsis";
    SYNAPSIS_FILESYSTEM_NODE = "${pkgs-stable.nodejs_24}/bin/node";
  } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
    # Use Vize's supported source selector on Linux with older host glibc.
    VIZE_EX_BUILD = "1";
  };

  packages = with pkgs-stable; [
    git
    figlet
    lolcat
    watchman
    beam28Packages.elixir-ls
    portaudio
    speexdsp
    pkg-config
    stdenv.cc
  ] ++ lib.optionals stdenv.hostPlatform.isLinux [
    inotify-tools
    python3
  ];

  languages.rust = lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    enable = true;
    channel = "stable";
    version = "1.99.0";
    components = [ "rustc" "cargo" ];
    lsp.enable = false;
  };

  languages.elixir.enable = true;
  languages.elixir.package = pkgs-stable.beam28Packages.elixir;

  languages.javascript.enable = true;
  languages.javascript.package = pkgs-stable.nodejs_22;

  processes.synapsis = {
    exec = "mix synapsis.run";
  };

  scripts.hello.exec = ''
    figlet -w 120 $GREET | lolcat
  '';

  enterShell = ''
    hello
  '';

}
