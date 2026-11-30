{ config, pkgs, ... }:

{
  # Boot configuration with Nvidia kernel parameters
  boot = {
    loader = {
      systemd-boot.enable = true;
      efi.canTouchEfiVariables = true;
    };
    kernelPackages = pkgs.linuxPackages_latest;
    kernelParams = [
      "nvidia-drm.modeset=1"
      "nvidia-drm.fbdev=1"
    ];
    plymouth.enable = true;

    # Kernel 7.3 added hid-steelseries-arctis, which claims the Arctis 7 dongle
    # (1038:12ad). ~3s after it binds, the hub port drops ("disabled by hub
    # (EMI?)") and the headset vanishes. hid-generic (the 7.2 behaviour) is fine.
    # Retry dropping this on a future kernel: remove, rebuild, replug, check
    # `journalctl -k | grep 1-1-port1`.
    blacklistedKernelModules = [ "hid_steelseries_arctis" ];

    # Fix Elgato Cam Link 4K
    extraModprobeConfig = ''
      options uvcvideo nodrop=0
      options uvcvideo quirks=0
    '';
  };

  # Hardware graphics configuration
  hardware.graphics = {
    enable = true;
    enable32Bit = true;
  };

  # Nvidia GPU configuration
  services.xserver.videoDrivers = [ "nvidia" ];
  hardware.nvidia = {
    modesetting.enable = true;
    powerManagement.enable = false;
    open = true;
    nvidiaSettings = true;
    package = config.boot.kernelPackages.nvidiaPackages.stable;
  };

  # GPU access inside containers (CDI for features/containers.nix podman)
  hardware.nvidia-container-toolkit.enable = true;

  # Build CUDA kernels ONLY for this box's GPU (RTX 4090 = compute capability
  # 8.9) instead of every architecture nixpkgs supports. Dramatically shortens
  # from-source CUDA builds (whisper.cpp, llama.cpp) — one arch instead of ~8.
  nixpkgs.config.cudaCapabilities = [ "8.9" ];

  # CUDA-enabled btop (common/cli.nix enables programs.btop)
  home-manager.users.michael.programs.btop.package = pkgs.btop.override { cudaSupport = true; };

  # CUDA build + GPU tuning of the local LLM server (features/local-llm.nix)
  services.llama-cpp = {
    package = pkgs.llama-cpp.override { cudaSupport = true; };
    settings = {
      n-gpu-layers = 999; # offload the whole model to the GPU (default is 0 = CPU only!)
      ctx-size = 131072; # Hermes Agent requires >= 64k; VRAM-dependent (KV cache grows with it)
      parallel = 1;
      flash-attn = "on";
      # 4-bit KV cache: roughly a quarter of f16's context VRAM, which is what
      # lets the 17GB 27B run at 128k ctx in 24GB. Not free — K is the more
      # quantization-sensitive half; q8_0 K is the first step up if long
      # agent sessions get sloppy (check nvidia-smi headroom after).
      cache-type-k = "q4_0";
      cache-type-v = "q4_0";
    };
  };

  # Nvidia-specific environment variables for Wayland
  environment.sessionVariables = {
    NIXOS_OZONE_WL = "1";
    GBM_BACKEND = "nvidia-drm";
    __GLX_VENDOR_LIBRARY_NAME = "nvidia";
    LIBVA_DRIVER_NAME = "nvidia";
    __GL_GSYNC_ALLOWED = "1";
    __GL_VRR_ALLOWED = "1";
    WLR_NO_HARDWARE_CURSORS = "1";
    __GL_THREADED_OPTIMIZATION = "1";
  };

  # BTRFS auto-scrub
  services.btrfs.autoScrub = {
    enable = true;
    interval = "weekly";
    fileSystems = [ "/" ];
  };

  # Enable CD/DVD burning with proper capabilities
  security.wrappers.cdrecord = {
    source = "${pkgs.cdrtools}/bin/cdrecord";
    capabilities = "cap_sys_resource,cap_dac_override,cap_sys_admin,cap_sys_nice,cap_net_bind_service,cap_ipc_lock,cap_sys_rawio+eip";
    owner = "root";
    group = "cdrom";
    permissions = "u+rx,g+x";
  };

  # USB udev rules (specific devices)
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="usb", ATTRS{idVendor}=="0fd9", ATTRS{idProduct}=="0066", ATTR{power/control}="on"
  '';
}
