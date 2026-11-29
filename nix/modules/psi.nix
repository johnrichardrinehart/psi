{
  config,
  lib,
  pkgs,
  evalPsi,
  appliedModules,
  ...
}:
let
  base = config.package.unwrapped or config.package;
  uniquePlugins = lib.unique config.plugins;

  pluginRuntimeInputs = lib.unique (
    lib.concatMap (plugin: plugin.psiRuntimeInputs or [ ]) uniquePlugins
  );
  allRuntimeInputs = lib.unique (config.extraPackages ++ pluginRuntimeInputs);

  hasExtensions = uniquePlugins != [ ];
  needsWrapper = hasExtensions || allRuntimeInputs != [ ] || config.extraEnv != { };

  extensionsDir =
    if hasExtensions then
      pkgs.runCommand "psi-extensions" { } ''
        set -euo pipefail
        mkdir -p "$out/share/psi/extensions"

        link_entry() {
          local src="$1"
          local name="$2"
          local dst="$out/share/psi/extensions/$name"
          if [ -e "$dst" ] || [ -L "$dst" ]; then
            echo "error: duplicate psi extension entry '$name'" >&2
            exit 1
          fi
          ln -s "$src" "$dst"
        }

        add_plugin() {
          local plugin="$1"
          if [ -d "$plugin/share/psi/extensions" ]; then
            for entry in "$plugin/share/psi/extensions"/*; do
              [ -e "$entry" ] || continue
              link_entry "$entry" "$(basename "$entry")"
            done
          elif [ -d "$plugin" ]; then
            for entry in "$plugin"/*; do
              [ -e "$entry" ] || continue
              link_entry "$entry" "$(basename "$entry")"
            done
          elif [ -f "$plugin" ]; then
            local base_name
            base_name="$(basename "$plugin")"
            if [[ "$base_name" =~ ^[0-9a-z]{32}-(.+)$ ]]; then
              base_name="''${BASH_REMATCH[1]}"
            fi
            link_entry "$plugin" "$base_name"
          else
            echo "error: psi plugin path does not exist: $plugin" >&2
            exit 1
          fi
        }

        ${lib.concatMapStringsSep "\n" (
          plugin:
          let
            source = if builtins.isPath plugin then builtins.path { path = plugin; } else plugin;
          in
          "add_plugin ${lib.escapeShellArg "${source}"}"
        ) uniquePlugins}
      ''
    else
      null;

  wrapperArgs =
    lib.optionals hasExtensions [
      "--suffix"
      "PSI_EXTENSIONS_DIR"
      ":"
      "${extensionsDir}/share/psi/extensions"
    ]
    ++ lib.optionals (allRuntimeInputs != [ ]) [
      "--prefix"
      "PATH"
      ":"
      (lib.makeBinPath allRuntimeInputs)
    ]
    ++ lib.concatLists (
      lib.mapAttrsToList (name: value: [
        "--set"
        name
        value
      ]) config.extraEnv
    );

  mkWithModules =
    extraModules:
    (evalPsi {
      package = base;
      modules = appliedModules ++ extraModules;
    }).config.wrapper;

  mkWithPlugins =
    plugins:
    mkWithModules [
      {
        inherit plugins;
      }
    ];

  sharedPassthru = (base.passthru or { }) // {
    unwrapped = base;
    psiWrapperModules = appliedModules;
    inherit config;
    inherit (config)
      plugins
      extraPackages
      extraEnv
      extensionsDir
      ;
    withModules = mkWithModules;
    withPlugins = mkWithPlugins;
  };

  wrappedPackage =
    if !needsWrapper then
      base.overrideAttrs (old: {
        passthru = (old.passthru or { }) // sharedPassthru;
      })
    else
      pkgs.runCommandCC "${base.pname or "psi"}-with-plugins-${base.version or "0"}"
        {
          nativeBuildInputs = [ pkgs.buildPackages.makeBinaryWrapper ];
          passthru = sharedPassthru;
          meta = base.meta or { mainProgram = "psi"; };
        }
        ''
          set -eo pipefail
          mkdir -p "$out/bin"

          for entry in "${base}"/*; do
            [ -e "$entry" ] || continue
            name="$(basename "$entry")"
            if [ "$name" != "bin" ]; then
              ln -s "$entry" "$out/$name"
            fi
          done

          for bin in "${base}/bin"/*; do
            [ -e "$bin" ] || continue
            name="$(basename "$bin")"
            if [ "$name" != "psi" ]; then
              ln -s "$bin" "$out/bin/$name"
            fi
          done

          makeWrapper "${base}/bin/psi" "$out/bin/psi" ${lib.escapeShellArgs wrapperArgs}
        '';
in
{
  options = {
    package = lib.mkOption {
      type = lib.types.package;
      description = "Base unwrapped psi package.";
    };

    plugins = lib.mkOption {
      type = lib.types.listOf (lib.types.either lib.types.package lib.types.path);
      default = [ ];
      description = ''
        Lua extension plugins bundled with psi. Each entry may be a package
        containing share/psi/extensions/, a directory containing *.lua entries,
        or a single .lua file.
      '';
    };

    extraPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      description = "Extra runtime packages prefixed onto PATH for psi and its plugins.";
    };

    extraEnv = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Extra environment variables set on the wrapped psi binary.";
    };

    extensionsDir = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      readOnly = true;
      description = "Merged extensions directory derivation exposed through PSI_EXTENSIONS_DIR.";
    };

    wrapper = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      description = "Final psi package wrapped with configured plugins and environment.";
    };
  };

  config = {
    inherit extensionsDir;
    wrapper = wrappedPackage;
  };
}
