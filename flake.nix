{
  description = "psi coding agent";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      treefmt-nix,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      eachDefaultSystem =
        f:
        let
          bySystem = nixpkgs.lib.genAttrs systems f;
        in
        nixpkgs.lib.foldl' nixpkgs.lib.recursiveUpdate { } (
          map (system: nixpkgs.lib.mapAttrs (_: value: { ${system} = value; }) bySystem.${system}) systems
        );
    in
    eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs { inherit system; };
        inherit (pkgs) lib;

        psiMeta = {
          description = "psi coding agent";
          homepage = "https://github.com/siraben/psi-coding-agent";
          license = lib.licenses.mit;
          platforms = lib.platforms.unix;
          mainProgram = "psi";
        };

        appendNixCFlags =
          old: cFlags:
          let
            prevRaw = (old.env or { }).NIX_CFLAGS_COMPILE or (old.NIX_CFLAGS_COMPILE or "");
            prev = if prevRaw == null then "" else toString prevRaw;
            next = if prev == "" then cFlags else "${prev} ${cFlags}";
          in
          if old ? env then
            {
              env = old.env // {
                NIX_CFLAGS_COMPILE = next;
              };
            }
          else
            {
              NIX_CFLAGS_COMPILE = next;
            };

        luaWithFlags =
          p: cFlags:
          p.lua5_5.overrideAttrs (
            old:
            (appendNixCFlags old cFlags)
            // {
              postConfigure = lib.optionalString ((old.postConfigure or null) != null) old.postConfigure + ''
                makeFlagsArray+=("CFLAGS=${cFlags} -fPIC \$(SYSCFLAGS)")
              '';
            }
          );

        zlibWithFlags =
          p: cFlags:
          p.zlib.overrideAttrs (
            old:
            let
              base = appendNixCFlags old cFlags;
            in
            base
            // {
              env = (base.env or (old.env or { })) // {
                CFLAGS = "${cFlags} -fPIC";
              };
            }
          );

        # Minimal curl with mbedTLS compiled with explicit optimization flags.
        mbedtlsLibOnly =
          p: cFlags:
          p.mbedtls.overrideAttrs (
            old:
            (appendNixCFlags old cFlags)
            // {
              cmakeFlags = (old.cmakeFlags or [ ]) ++ [
                "-DENABLE_PROGRAMS=OFF"
                "-DENABLE_TESTING=OFF"
                "-DCMAKE_BUILD_TYPE=Release"
                "-DCMAKE_C_FLAGS_RELEASE=${cFlags}"
              ];
              postConfigure = "";
            }
          );

        curlWithMbedtls =
          p: cFlags:
          let
            mbedtls = mbedtlsLibOnly p cFlags;
            zlib = zlibWithFlags p cFlags;
          in
          (p.curl.override {
            inherit zlib;
            brotliSupport = false;
            http2Support = false;
            opensslSupport = false;
            idnSupport = false;
            http3Support = false;
            pslSupport = false;
            scpSupport = false;
            gssSupport = false;
            zstdSupport = false;
          }).overrideAttrs
            (
              old:
              let
                base = appendNixCFlags old cFlags;
              in
              base
              // {
                env = (base.env or (old.env or { })) // {
                  CFLAGS = cFlags;
                };
                configureFlags = p.lib.remove "--without-ssl" old.configureFlags ++ [
                  "--with-mbedtls=${p.lib.getDev mbedtls}"
                  "--with-ca-bundle=${p.cacert}/etc/ssl/certs/ca-bundle.crt"
                ];
                propagatedBuildInputs = old.propagatedBuildInputs ++ [ mbedtls ];
                nativeCheckInputs = p.lib.remove p.openssl (old.nativeCheckInputs or [ ]);
              }
            );

        ghosttyVtWithFlags =
          p:
          {
            zigCpu ? "baseline",
            zigTarget ? null,
            optimize ? "ReleaseFast",
          }:
          (p.libghostty-vt.override { inherit optimize; }).overrideAttrs (old: {
            zigBuildFlags =
              map (f: if f == "-Dcpu=baseline" then "-Dcpu=${zigCpu}" else f) old.zigBuildFlags
              ++ p.lib.optionals (zigTarget != null) [ "-Dtarget=${zigTarget}" ];
          });

        defaultCFlags = "-O3";
        curlPkg = curlWithMbedtls pkgs defaultCFlags;
        luaPkg = luaWithFlags pkgs defaultCFlags;
        zlibPkg = zlibWithFlags pkgs defaultCFlags;
        ghosttyVtPkg = ghosttyVtWithFlags pkgs { };

        treefmtEval = treefmt-nix.lib.evalModule pkgs {
          projectRootFile = "flake.nix";
          programs.rustfmt.enable = true;
          programs.nixfmt.enable = true;
          programs.stylua.enable = true;
          settings.formatter.stylua.excludes = [ "tests/**" ];
        };

        mkPsi =
          {
            p ? pkgs,
            pname ? "psi",
            withGhosttyVt ? true,
            cFlags ? defaultCFlags,
            rustFlags ? "",
            zigCpu ? "baseline",
            zigTarget ? null,
            extraMeta ? { },
          }:
          let
            psiHelpers = p.callPackage ./nix/with-plugins.nix { };
            canExecute = p.stdenv.buildPlatform.canExecute p.stdenv.hostPlatform;
            targetLua = luaWithFlags p cFlags;
            targetZlib = zlibWithFlags p cFlags;
            targetCurl = curlWithMbedtls p cFlags;
            targetGhosttyVt = ghosttyVtWithFlags p {
              inherit zigCpu zigTarget;
              optimize = "ReleaseFast";
            };
            rustTargetEnv = lib.toUpper (
              builtins.replaceStrings [ "-" ] [ "_" ] p.stdenv.hostPlatform.rust.rustcTarget
            );
            unwrapped = p.rustPlatform.buildRustPackage (finalAttrs: {
              inherit pname;
              version = "0.4.0";
              src = lib.cleanSource ./.;

              cargoLock.lockFile = ./Cargo.lock;

              nativeBuildInputs = [ p.buildPackages.pkg-config ];

              buildInputs = [
                targetLua
                targetCurl
                targetZlib
              ]
              ++ lib.optionals withGhosttyVt [ targetGhosttyVt ];

              buildNoDefaultFeatures = !withGhosttyVt;
              buildFeatures = lib.optionals (!withGhosttyVt) [
                "tui"
                "ansi"
                "color"
                "mcp"
                "repl-editline"
              ];

              doCheck = canExecute;
              stripAllList = [ "bin" ];

              env = {
                PSI_CA_BUNDLE_FILE = "${p.cacert}/etc/ssl/certs/ca-bundle.crt";
                PSI_LUA_BOOT_FILE = "";
                PSI_GIT_COMMIT = self.shortRev or self.dirtyShortRev or "unknown";
              }
              // lib.optionalAttrs (rustFlags != "") {
                "CARGO_TARGET_${rustTargetEnv}_RUSTFLAGS" = rustFlags;
              };

              postInstall = ''
                install -Dm644 lua/boot.lua "$out/share/psi/boot.lua"
                (
                  cd lua
                  find psi -type f -name '*.lua' -exec install -Dm644 {} "$out/share/psi/{}" \;
                )
                install -Dm644 psi.1 "$out/share/man/man1/psi.1"
              '';

              passthru.tests = lib.optionalAttrs canExecute (
                let
                  pkgPlugin = p.runCommand "psi-test-pkg-plugin" { } ''
                    mkdir -p "$out/share/psi/extensions/pkg_helper"
                    cat > "$out/share/psi/extensions/pkg_helper/msg.lua" <<'EOF'
                    return { greeting = "from-pkg-helper" }
                    EOF
                    cat > "$out/share/psi/extensions/pkg_plugin.lua" <<'EOF'
                    local src = debug.getinfo(1, "S").source:match("^@(.*)$")
                    local dir = src:match("^(.*)/[^/]+$")
                    return function(psi)
                      local msg = dofile(dir .. "/pkg_helper/msg.lua")
                      psi._test_pkg_plugin = msg.greeting
                    end
                    EOF
                  '';
                  wrapped =
                    ((psiHelpers.addWithPlugins finalAttrs.finalPackage).withPlugins [ pkgPlugin ]).withPlugins
                      [ ./nix/test-plugin.lua ];
                  wrappedWithEnv = psiHelpers.wrapPsi {
                    package = wrapped;
                    modules = [ { extraEnv.PSI_TEST_MARKER = "module-env-ok"; } ];
                  };
                in
                {
                  version = p.runCommand "${finalAttrs.pname}-version" { } ''
                    ${finalAttrs.finalPackage}/bin/psi --version > "$out"
                  '';
                  with-plugins = p.runCommand "${finalAttrs.pname}-with-plugins-test" { } ''
                    set -euo pipefail
                    tmp="$(mktemp -d)"
                    trap 'rm -rf "$tmp"' EXIT
                    export HOME="$tmp/home"
                    export XDG_CONFIG_HOME="$tmp/config"
                    export XDG_STATE_HOME="$tmp/state"
                    export XDG_CACHE_HOME="$tmp/cache"
                    mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME" "$tmp/user-ext"

                    cat > "$tmp/user-ext/user_plugin.lua" <<'EOF'
                    return function(psi)
                      psi._test_user_plugin = "from-user"
                    end
                    EOF

                    out1="$(${wrappedWithEnv}/bin/psi --eval 'return table.concat({ tostring(psi._test_pkg_plugin), tostring(psi._test_file_plugin), tostring(os.getenv("PSI_TEST_MARKER")) }, "|")')"
                    test "$out1" = "from-pkg-helper|from-file|module-env-ok"

                    out2="$(PSI_EXTENSIONS_DIR="$tmp/user-ext" ${wrappedWithEnv}/bin/psi --eval 'return table.concat({ tostring(psi._test_pkg_plugin), tostring(psi._test_file_plugin), tostring(psi._test_user_plugin) }, "|")')"
                    test "$out2" = "from-pkg-helper|from-file|from-user"

                    out3="$(${wrappedWithEnv}/bin/psi --no-extensions --eval 'return tostring(psi._test_pkg_plugin) .. "|" .. tostring(psi._test_file_plugin)')"
                    test "$out3" = "nil|nil"

                    printf '%s\n%s\n%s\n' "$out1" "$out2" "$out3" > "$out"
                  '';
                }
              );

              meta = psiMeta // extraMeta;
            });
          in
          psiHelpers.addWithPlugins unwrapped;

        uz801Pkgs = if system == "aarch64-linux" then pkgs else pkgs.pkgsCross.aarch64-multiplatform;

        psiBuildNative = pkgs.writeShellApplication {
          name = "psi-build-native";
          text = ''
            set -euo pipefail
            target_dir="''${PSI_NATIVE_TARGET_DIR:-target/native}"
            export RUSTFLAGS="-C target-cpu=native ''${RUSTFLAGS:-}"
            export CFLAGS="-O3 -march=native ''${CFLAGS:-}"
            cargo build --release --target-dir "$target_dir" "$@"
            echo "Built native psi binary: $target_dir/release/psi"
          '';
        };
      in
      {
        packages = {
          psi = mkPsi { };
          psi-no-ghostty-vt = mkPsi {
            pname = "psi-no-ghostty-vt";
            withGhosttyVt = false;
          };
          default = self.packages.${system}.psi;
        }
        // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          psi-uz801 = mkPsi {
            p = uz801Pkgs;
            pname = "psi-uz801";
            cFlags = "-O3 -mcpu=cortex-a53+crc+nocrypto -mtune=cortex-a53";
            rustFlags = "-C target-cpu=cortex-a53 -C target-feature=+crc,-crypto,-aes,-sha2";
            zigCpu = "cortex_a53+crc-crypto";
            zigTarget = "aarch64-linux-gnu";
            extraMeta.description = "psi coding agent tuned for UZ801 (ARM Cortex-A53 r0p0 +crc -crypto)";
          };
        };

        formatter = treefmtEval.config.build.wrapper;

        checks = {
          formatting = treefmtEval.config.build.check self;
          psi = self.packages.${system}.psi;
        };

        devShells.default = pkgs.mkShell {
          packages = [
            pkgs.cargo
            pkgs.rustc
            pkgs.clippy
            pkgs.rustfmt
            pkgs.pkg-config
            luaPkg
            curlPkg
            zlibPkg
            ghosttyVtPkg
            psiBuildNative
            pkgs.nixfmt
            pkgs.stylua
            pkgs.lua54Packages.luacheck
            pkgs.fd
            pkgs.ripgrep
            (pkgs.python3.withPackages (ps: [
              ps.pexpect
              ps.pyte
              ps.pytest
            ]))
          ];

          env = {
            PSI_CA_BUNDLE_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          };
        };
      }
    )
    // {
      lib = {
        evalPsi =
          {
            pkgs,
            package ? self.packages.${pkgs.stdenv.hostPlatform.system}.default,
            modules ? [ ],
          }:
          (pkgs.callPackage ./nix/with-plugins.nix { }).evalPsi {
            inherit package modules;
          };
        wrapPsi = args: (self.lib.evalPsi args).config.wrapper;
      };
      nixosModules.default = import ./nix/modules/nixos.nix { inherit self; };
      homeManagerModules.default = import ./nix/modules/home-manager.nix { inherit self; };
    };
}
