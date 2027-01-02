# Needs the "netns@wg" and "wg" services from your Deluge module.
{ config, lib, pkgs, ... }:

let
  domain = "flacora.fschn.org";
  version = "1.1.0";

  # Where downloaded music is stored. Inside the service it is mounted over
  # Flacora's default download folder.
  musicRoot = "/tank/Photos";
  musicDir = "${musicRoot}/flacora";
  downloadDir = "/var/lib/flacora/Music/Flacora";

  # DNS server used by Flacora, reached through the tunnel. Use your VPN
  # provider's DNS server here if it has one.
  vpnDns = "10.2.0.1";
  vpnResolvConf = pkgs.writeText "flacora-resolv.conf" "nameserver ${vpnDns}\n";

  # Upstream release, run inside an FHS environment so that the helper binaries
  # Flacora downloads at runtime (extensions, CloakBrowser) can also start.
  flacora = pkgs.appimageTools.wrapType2 {
    pname = "flacora";
    inherit version;
    src = pkgs.fetchurl {
      url = "https://github.com/spotbye/Flacora/releases/download/v${version}/Flacora-${version}-linux-x64.AppImage";
      hash = "sha256-tdBeZlv1/pv5aGUmHP98WZCfHzM3Rz26PgVwAJ7IA9o=";
    };
    extraPkgs = p: with p; [
      alsa-lib
      fontconfig
      libxkbcommon
      libx11
      libxcursor
      libxi
      libxcb
      ffmpeg
      zenity # file and folder dialogs
    ];
  };

  openboxConfig = pkgs.writeText "flacora-openbox.xml" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <openbox_config xmlns="http://openbox.org/3.4/rc">
      <applications>
        <application class="*" type="normal">
          <decor>no</decor>
          <maximized>true</maximized>
        </application>
      </applications>
    </openbox_config>
  '';

  serviceUser = {
    User = "flacora";
    Group = "flacora";
    Restart = "always";
    RestartSec = 3;
  };
in
{
  users.users.flacora = {
    isSystemUser = true;
    group = "flacora";
    home = "/var/lib/flacora";
  };
  users.groups.flacora = { };
  users.groups.media = { };

  # Virtual X display with a built-in VNC server, reachable only via a Unix socket.
  systemd.services.flacora-vnc = {
    description = "Virtual display for Flacora";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = serviceUser // {
      RuntimeDirectory = "flacora";
      RuntimeDirectoryMode = "0750";
      ExecStart = lib.concatStringsSep " " [
        "${pkgs.tigervnc}/bin/Xvnc :99"
        "-SecurityTypes None" # access is limited by Tailscale
        "-rfbunixpath /run/flacora/vnc.sock -rfbunixmode 0660"
        "-rfbport -1 -nolisten tcp"
        "-geometry 1440x900 -depth 24"
      ];
      ExecStartPost = pkgs.writeShellScript "wait-for-x" ''
        for _ in $(${pkgs.coreutils}/bin/seq 50); do
          [ -S /tmp/.X11-unix/X99 ] && exit 0
          ${pkgs.coreutils}/bin/sleep 0.2
        done
        exit 1
      '';
    };
  };

  # Creates the music folder, but only once /tank/Photos is there.
  systemd.services.flacora-dirs = {
    description = "Create Flacora's music folder";
    after = [ "zfs-mount.service" ];
    unitConfig = {
      RequiresMountsFor = musicRoot;
      AssertPathIsDirectory = musicRoot;
    };
    serviceConfig.Type = "oneshot";
    script = "install -d -o flacora -g media -m 2775 ${musicDir}";
  };

  systemd.services.flacora = {
    description = "Flacora";
    wantedBy = [ "multi-user.target" ];
    requires = [ "flacora-vnc.service" "flacora-dirs.service" "nscd.service" ];
    # If the tunnel or its namespace stops, Flacora stops with it.
    bindsTo = [ "netns@wg.service" "wg.service" ];
    after = [ "flacora-vnc.service" "flacora-dirs.service" "netns@wg.service" "wg.service" "nscd.service" ];
    partOf = [ "flacora-vnc.service" ];
    environment = {
      DISPLAY = ":99";
      HOME = "/var/lib/flacora";
      GSK_RENDERER = "cairo"; # no GPU needed for the zenity dialogs
    };
    serviceConfig = serviceUser // {
      StateDirectory = "flacora";
      StateDirectoryMode = "0700"; # extensions and sessions stay private
      WorkingDirectory = "/var/lib/flacora";
      BindPaths = [ "${musicDir}:${downloadDir}" ];
      UMask = "0002"; # downloads are group-writable

      # The app and everything it starts see only "lo" and "wg0".
      NetworkNamespacePath = "/run/netns/wg";
      BindReadOnlyPaths = [ "${vpnResolvConf}:/etc/resolv.conf" ];
      # Without this, DNS lookups would be answered by nscd outside the VPN.
      InaccessiblePaths = [ "/run/nscd" ];
    };
    script = ''
      ${pkgs.openbox}/bin/openbox --config-file ${openboxConfig} &
      exec ${flacora}/bin/flacora
    '';
  };

  # Keep /run/nscd in place across nscd restarts, so that it stays hidden above.
  systemd.services.nscd.serviceConfig.RuntimeDirectoryPreserve = "yes";

  # Bridges the browser's WebSocket to the VNC socket.
  systemd.services.flacora-websockify = {
    description = "noVNC WebSocket bridge for Flacora";
    wantedBy = [ "multi-user.target" ];
    requires = [ "flacora-vnc.service" ];
    after = [ "flacora-vnc.service" ];
    partOf = [ "flacora-vnc.service" ];
    serviceConfig = serviceUser // {
      ExecStart = "${pkgs.python3Packages.websockify}/bin/websockify --unix-target=/run/flacora/vnc.sock 127.0.0.1:6080";
    };
  };

  services.nginx = {
    enable = true;
    recommendedProxySettings = true;
    recommendedTlsSettings = true;

    virtualHosts.${domain} = {
      useACMEHost = "fschn.org";
      forceSSL = true;
      root = "${pkgs.novnc}/share/webapps/novnc";

      locations."= /".return = "302 /vnc.html?autoconnect=true&resize=remote";
      locations."/websockify" = {
        proxyPass = "http://127.0.0.1:6080";
        proxyWebsockets = true;
        extraConfig = ''
          # Stops other websites open in your browser from connecting.
          if ($http_origin != "https://${domain}") { return 403; }
          proxy_read_timeout 7d;
          proxy_send_timeout 7d;
        '';
      };
    };
  };
}
