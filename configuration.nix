# RTFM
# Help is available in the configuration.nix(5) man page, on
# https://search.nixos.org/options and in the NixOS manual (`nixos-help`).

{
  pkgs,
  inputs,
  ...
}:
let
  ai = with pkgs; [
    claude-code
    antigravity-cli
  ];
  browsers = with pkgs; [
    brave
    google-chrome
    inputs.helium.packages.${pkgs.stdenv.hostPlatform.system}.default
    heliumNewWindow
  ];
  # Opens links in a new window so they land on the current niri workspace,
  # instead of being handed to Helium's last-focused window on another one.
  heliumNewWindow = pkgs.makeDesktopItem {
    name = "helium-newwindow";
    desktopName = "Helium (New Window)";
    exec = "helium --new-window %U";
    icon = "helium";
    noDisplay = true;
    mimeTypes = [
      "text/html"
      "text/xml"
      "application/xhtml+xml"
      "x-scheme-handler/http"
      "x-scheme-handler/https"
    ];
  };
  dmsDeps = with pkgs; [
    adwaita-icon-theme
    cliphist
    dsearch
    cups-pk-helper
    wl-clipboard
  ];
  editors = with pkgs; [
    neovim
    neovide
    zed-editor
    tree-sitter
  ];
  terminals = with pkgs; [
    ghostty
    foot
  ];
  utils = with pkgs; [
    btop
    fd
    fzf
    git
    gh
    nodejs
    ripgrep
    zip
    unzip
    p7zip
    unrar
    lz4
    libarchive
    lazygit
    hours
  ];
  emojiPicker = pkgs.writeShellScriptBin "emoji-picker" ''
    css="$HOME/.config/gtk-4.0/dank-colors.css"
    c() {
      sed -n "s/^@define-color $1 #\([0-9a-fA-F]\{6\}\);.*/\1/p" "$css" 2>/dev/null | head -1
    }
    bg=$(c popover_bg_color)
    fg=$(c popover_fg_color)
    sel=$(c accent_bg_color)
    selfg=$(c accent_fg_color)
    [ -n "$bg" ] || bg=1a1c1e
    [ -n "$fg" ] || fg=e2e2e5
    [ -n "$sel" ] || sel=04677e
    [ -n "$selfg" ] || selfg=ffffff
    export PATH=${pkgs.fuzzel}/bin:${pkgs.wtype}/bin:$PATH
    exec ${pkgs.rofimoji}/bin/rofimoji \
      --selector fuzzel \
      --typer wtype \
      --action type copy \
      --prompt "emoji " \
      --selector-args "--background=''${bg}ff --text-color=''${fg}ff --selection-color=''${sel}ff --selection-text-color=''${selfg}ff --border-color=''${sel}ff --match-color=''${sel}ff" \
      "$@"
  '';
  misc = with pkgs; [
    emojiPicker
    google-cursor
    loupe
    localsend
    yazi

    # TODO: Add Dev Shell to ~/.config and remove these
    nil
    nixfmt

    starship
    vlc
    mpv
    nautilus
    gcc
  ];
in
{
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  nixpkgs = {
    config.allowUnfree = true;
  };

  boot = {
    loader.systemd-boot.enable = true;
    loader.efi.canTouchEfiVariables = true;
    kernelPackages = pkgs.linuxPackages_latest;
  };

  time.timeZone = "Asia/Kolkata";
  i18n = {
    defaultLocale = "en_US.UTF-8";
    extraLocaleSettings = {
      LC_ADDRESS = "en_IN";
      LC_IDENTIFICATION = "en_IN";
      LC_MEASUREMENT = "en_IN";
      LC_MONETARY = "en_IN";
      LC_NAME = "en_IN";
      LC_NUMERIC = "en_US.UTF-8";
      LC_PAPER = "en_IN";
      LC_TELEPHONE = "en_IN";
      LC_TIME = "en_IN";
    };
  };

  # TODO: Prevent exposing hostname to wifi networks
  networking = {
    networkmanager = {
      enable = true;
    };
  };

  hardware = {
    graphics = {
      enable = true;
    };
  };

  virtualisation.docker.enable = true;

  fonts.packages = [
    pkgs.nerd-fonts.fira-code
  ];

  services = {
    pipewire = {
      enable = true;
      pulse.enable = true;
      alsa.enable = true;
    };

    upower.enable = true;
    flatpak.enable = true;

    emacs = {
      enable = true;
      package = pkgs.emacs31-pgtk;
    };
  };

  users.users.yash = {
    isNormalUser = true;
    description = "Yash Shinde";
    extraGroups = [
      "networkmanager"
      "wheel"
      "docker"
      "video"
      "render"
      "tty"
      "dialout"
      "input"
      "uinput"
    ];
  };

  systemd.user.services.mouseless = {
    description = "Mouseless";
    wantedBy = [ "graphical-session.target" ];
    partOf = [ "graphical-session.target" ];
    after = [ "graphical-session.target" ];
    serviceConfig = {
      ExecStartPre = "${pkgs.coreutils}/bin/sleep 10";
      ExecStart = "${pkgs.flatpak}/bin/flatpak run net.sonuscape.mouseless";
      ExecStop = "${pkgs.flatpak}/bin/flatpak kill net.sonuscape.mouseless";
      Restart = "on-failure";
    };
  };

  programs = {
    bash.loginShellInit = ''
      # niri-session re-execs $SHELL as a login shell, which re-enters this
      # hook; the sentinel stops that from looping forever.
      if [ "$(tty)" = "/dev/tty1" ] && [ -z "$NIRI_SESSION_STARTED" ]; then
        export NIRI_SESSION_STARTED=1
        mkdir -p "$HOME/.local/state"
        exec niri-session 2>"$HOME/.local/state/niri-session.log"
      fi
    '';
    direnv = {
      enable = true;
      nix-direnv.enable = true;
    };
    dms-shell.enable = true;
    firefox.enable = true;
    fish.enable = true;
    niri.enable = true;
    zoxide = {
      enable = true;
    };
  };

  environment = {
    systemPackages = misc ++ ai ++ browsers ++ dmsDeps ++ editors ++ terminals ++ utils;

    variables = {
      XCURSOR_THEME = "GoogleDot-Blue";
      XCURSOR_SIZE = "21";
      EDITOR = "nvim";
      VISUAL = "nvim";
      NEOVIDE_FRAME = "none";
      NPM_CONFIG_PREFIX = "$HOME/.npm-global";
    };

    extraInit = ''
      export PATH="$HOME/.npm-global/bin:$PATH"
    '';
  };
}
