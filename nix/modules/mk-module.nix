{
  self,
  targetPath,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.psi;
  psiHelpers = pkgs.callPackage ../with-plugins.nix { };
  finalPackage = psiHelpers.wrapPsi {
    inherit (cfg) package;
    modules = [
      {
        inherit (cfg) plugins extraPackages extraEnv;
      }
    ]
    ++ cfg.modules;
  };
in
{
  options.programs.psi = {
    enable = lib.mkEnableOption "psi coding agent";

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "inputs.psi.packages.\${pkgs.stdenv.hostPlatform.system}.default";
      description = "Base psi package to wrap.";
    };

    plugins = lib.mkOption {
      type = lib.types.listOf (lib.types.either lib.types.package lib.types.path);
      default = [ ];
      description = "Psi Lua extension plugins to bundle with the installed binary.";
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

    modules = lib.mkOption {
      type = lib.types.listOf lib.types.deferredModule;
      default = [ ];
      description = "Additional psi wrapper modules evaluated with lib.evalModules.";
    };

    finalPackage = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      description = "Wrapped psi package installed when programs.psi.enable is true.";
    };
  };

  config = lib.mkMerge [
    { programs.psi.finalPackage = finalPackage; }
    (lib.setAttrByPath targetPath (lib.mkIf cfg.enable [ finalPackage ]))
  ];
}
