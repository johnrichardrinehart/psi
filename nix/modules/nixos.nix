{ self }:
import ./mk-module.nix {
  inherit self;
  targetPath = [
    "environment"
    "systemPackages"
  ];
}
