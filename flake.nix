{
  # The fleet repository a new Sextant console starts from (design 0014).
  # Every organisation gets these same files; what differs between them is
  # data in fleet.json, which the console edits. Nothing here needs changing
  # to run a fleet. An organisation with its own core, its own hardware
  # modules or its own stations adds them here, the way the BB Open overlay
  # does.
  #
  # flake.lock and catalog.json are generated together by
  # scripts/regen-starter.sh in the Sextant repository: the catalog describes
  # exactly the core the lock pins. Bump them together or not at all.
  description = "Sextant fleet repository";

  inputs = {
    # The core: hardening, desktops, disk layout, hardware scaffolding, and
    # the dawo.* options the console's settings page edits.
    # Pinned to DAWO-Core 0.3.0 (78c6c7b): the device module fills the core's
    # dawo.identity, which 0.3.0 introduced. hardwareProfiles below uses
    # hardware-generic-x86, which this pin and core main after it both carry
    # (a710f98 folded hardware-generic-intel/-amd into it and removed them).
    # Back to the branch, or to the v0.3.0 tag once it exists.
    dawo.url = "git+https://codeberg.org/DAWO/DAWO-Core.git?rev=78c6c7bfc8aaa1cdbd88fa563da61ec180443484";
    # Sextant: the generator that turns fleet.json into one NixOS host per
    # device, and the device module (agent, comin, integrations).
    sextant.url = "git+https://codeberg.org/DAWO/DAWO-Sextant.git";
    # One disko for the core and Sextant's default disk layout, so the
    # module is imported once.
    sextant.inputs.disko.follows = "dawo/disko";
    # DAWO-Core 0.3.0 has a Sextant input of its own; one Sextant, the one
    # pinned here, so the device module and the core agree on dawo.identity.
    dawo.inputs.sextant.follows = "sextant";
    # The core's blocks reach these through the `inputs` special argument;
    # follow its pins so there is one nixpkgs and one of everything else.
    nixpkgs.follows = "dawo/nixpkgs";
    nixpkgs-unstable.follows = "dawo/nixpkgs-unstable";
    nixos-hardware.follows = "dawo/nixos-hardware";
    disko.follows = "dawo/disko";
    home-manager.follows = "dawo/home-manager";
    comin.follows = "dawo/comin";
    nix-flatpak.follows = "dawo/nix-flatpak";
    nix-maid.follows = "dawo/nix-maid";
    lanzaboote.follows = "dawo/lanzaboote";
    agenix.follows = "dawo/agenix";
    deploy-rs.follows = "dawo/deploy-rs";
    rust-overlay.follows = "dawo/rust-overlay";
  };

  outputs = flakeInputs@{ self, nixpkgs, dawo, sextant, ... }:
    let
      system = "x86_64-linux";
      fleet = builtins.fromJSON (builtins.readFile ./fleet.json);
      lib = nixpkgs.lib;

      # Every DAWO-Core line in use: dawo, the organisation's line, and one
      # input per further line (dawo-0-4), which the console adds and removes
      # when a group follows another line.
      cores = lib.filterAttrs
        (name: _: name == "dawo" || builtins.match "dawo-[0-9]+-[0-9]+" name != null)
        flakeInputs;

      # Everything a device is built from, for one line: that line's own
      # nixpkgs, modules and inputs, so a device on a second line is
      # evaluated against its own nixpkgs and not the organisation's.
      line = core:
        let
          inputs = flakeInputs // core.inputs // { dawo = core; };
          inherit (inputs) home-manager;
          blocks = core.modules.nixos;

          # What every device gets, whatever its class.
          baseline = [
            sextant.nixosModules.device
            inputs.agenix.nixosModules.default
          ];

          # A laptop or desktop: the core's own client recipe, without its disk
          # layout. The disk is laid out by the device module's default (design
          # 0016), which is what the installer writes the passphrase for; a
          # fleet that wants another layout declares disko.devices.
          workplace = [
            blocks.boot-loader
            blocks.boot-plymouth-bzk
            blocks.profiles-dawo-generic
            blocks.maid-dawo-generic
          ];

          # A server or an imaging station is not a workplace: no desktop
          # profile, no boot splash, no user environment. The device module and
          # the core's defaults carry the rest (disk, agent, comin, hardening).
          headless = [
            blocks.boot-loader
            blocks.profiles-dawo-core
            blocks.services-auto-update
            blocks.services-identity
          ];

          # An imaging station (design 0018) serves its own network: DHCP, TFTP
          # with iPXE, and the netboot installer. Everything has a default
          # except the name of the imaging port, which comes from the hardware,
          # so it is data the console writes on the station entry. Without it
          # the machine stays a managed device and says so at build time rather
          # than handing out addresses on whichever port came first.
          stationModules = tag:
            let station = fleet.stations.${tag} or { }; in
            if (station.interface or "") == "" then
              [{
                warnings = [
                  ("station ${tag} has no imaging network port yet, so it hands out no addresses and boots nothing."
                    + " Set it in the console under Organisation -> Imaging stations.")
                ];
              }]
            else
              [
                sextant.nixosModules.station
                {
                  services.sextant-station = {
                    enable = true;
                    interface = station.interface;
                    uplink = if (station.uplink or "") == "" then null else station.uplink;
                    netboot = sextant.lib.mkNetboot { inherit self; };
                  };
                }
              ];

          # Every class the console can give a device (fleet.Classes in the Go
          # model) must build here. A class this fleet does not know does not
          # fail politely at the console: it fails the EVALUATION of that host,
          # and with it the gate, so one station enrolled from the USB used to
          # stop the whole fleet from building.
          classModules = {
            laptop = workplace;
            desktop = workplace;
            server = headless;
            station = headless;
            # An administrator's machine is a workplace that happens to hold the
            # keys to the fleet. What makes it different is the token registry
            # the device module wires from the fleet document (#10), not another
            # desktop.
            admin = workplace;
          };
          classExtras = {
            station = stationModules;
          };

          # An unknown class fails the evaluation, and so the console's gate,
          # rather than falling back to the wrong image.
          coreModulesForClass = context: class:
            assert nixpkgs.lib.assertMsg (classModules ? ${class})
              "${context}: class '${class}' has no image in this fleet repository";
            baseline ++ classModules.${class};
          coreModulesFor = tag:
            let class = fleet.devices.${tag}.class or "laptop"; in
            coreModulesForClass "device ${tag}" class
            ++ (if classExtras ? ${class} then classExtras.${class} tag else [ ]);
          coreModules = baseline ++ workplace;

          # Keyed by the hardware field the console writes when a device joins.
          # The names match hardware-profiles.json beside this file; a join that
          # finds no profile for the model falls back to one of these by CPU.
          # Both are the core's hardware-generic-x86, which carries the Intel and
          # the AMD profiles side by side; the two names stay because the console
          # picks by CPU.
          hardwareProfiles = {
            generic-intel = blocks.hardware-generic-x86;
            generic-amd = blocks.hardware-generic-x86;
            vm = { modulesPath, ... }: {
              imports = [
                blocks.hardware-dawo-base
                (modulesPath + "/profiles/qemu-guest.nix")
              ];
            };
          };

          specialArgsFor = tag: {
            inherit inputs;
            hostConfig = { name = tag; };
          };
          # No system.configurationRevision = self.rev here: a commit baked into
          # every system rebuilds every device. Devices report it from comin.
          extraModules = [
            home-manager.nixosModules.home-manager
            ({ config, ... }: {
              home-manager.extraSpecialArgs = {
                inherit inputs;
                hostConfig = { name = config.sextant.deviceTag; };
              };
            })
          ];

          catalogKeys = map (e: e.name)
            (builtins.fromJSON (builtins.readFile ./catalog.json));
        in
        {
          inherit (inputs) nixpkgs;
          inherit coreModules coreModulesFor coreModulesForClass classModules hardwareProfiles
            specialArgsFor extraModules catalogKeys;
        };

      # The organisation's line builds the catalog and, with an older
      # Sextant, every device.
      inherit (line dawo) coreModules coreModulesFor coreModulesForClass classModules hardwareProfiles
        specialArgsFor extraModules catalogKeys;
      appsDir = lib.optionalAttrs
        ((builtins.functionArgs sextant.lib.generator.mkFleet) ? appsDir && builtins.pathExists ./apps)
        { appsDir = ./apps; };
    in
    {
      # apps/<id>.nix (appsDir) is the module of each app in the console's app
      # library (Sextant ADR 0035), passed only to a generator that takes it.
      # A Sextant with mkFleetCores builds each device from the line its
      # group follows; an older one builds every device from dawo.
      nixosConfigurations =
        if sextant.lib.generator ? mkFleetCores then
          sextant.lib.generator.mkFleetCores {
            inherit fleet cores;
            build = _: core:
              let l = line core; in
              {
                inherit system;
                inherit (l) nixpkgs coreModules coreModulesFor hardwareProfiles catalogKeys specialArgsFor extraModules;
              } // appsDir;
          }
        else
          sextant.lib.generator.mkFleet ({
            inherit nixpkgs system fleet coreModules coreModulesFor hardwareProfiles
              catalogKeys specialArgsFor extraModules;
          } // appsDir);

      # The installation USB (design 0016): the console builds it through
      # the gate-runner and offers it under Add a laptop.
      packages.${system}.installer = sextant.lib.mkInstaller { inherit self; };

      # The settings vocabulary the console renders (Sextant ADR 0005), one
      # synthetic host per class so every entry says which classes have it.
      catalog =
        let
          exportHostFor = class:
            (sextant.lib.generator.mkFleet {
              inherit nixpkgs system coreModules hardwareProfiles
                specialArgsFor extraModules;
              coreModulesFor = _: coreModulesForClass "catalog export" class;
              # A fleet with no settings in it. The export reads the option
              # SURFACE of each class, never a value, and applying this
              # fleet's own settings to every class means applying a
              # workplace setting to a headless image: `dawo.desktop' does
              # not exist there, and the export died on it rather than
              # reporting which classes have the option. (A real host is
              # filtered by catalogKeys, which the export has no catalog to
              # pass - it is the thing being made.)
              fleet = {
                inherit (fleet) version;
                devices.catalog-export = {
                  inherit class;
                  hardware = "generic-intel";
                };
              };
            }).catalog-export;
        in
        sextant.lib.exportCatalogFromClassOptions
          (nixpkgs.lib.genAttrs (builtins.attrNames classModules)
            (class: (exportHostFor class).options));
    };
}
