{
  lib,
  pkgs,
}:
let
  module = ./modules/psi.nix;

  evalPsi =
    {
      package,
      modules ? [ ],
    }:
    let
      base = package.unwrapped or package;
      baseModule = {
        package = lib.mkDefault base;
      };
    in
    lib.evalModules {
      specialArgs = {
        inherit pkgs evalPsi;
        appliedModules = modules;
      };
      modules = [
        module
        baseModule
      ]
      ++ modules;
    };

  wrapPsi = args: (evalPsi args).config.wrapper;

  addWithPlugins =
    package:
    wrapPsi {
      inherit package;
    };
in
{
  inherit
    addWithPlugins
    evalPsi
    module
    wrapPsi
    ;
}
