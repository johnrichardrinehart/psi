{
  description = "psi coding agent (Zig host + libghostty-vt + Lua 5.5)";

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
      eachDefaultSystem =
        f:
        let
          systems = [
            "x86_64-linux"
            "aarch64-linux"
            "x86_64-darwin"
            "aarch64-darwin"
          ];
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
        isLinux = pkgs.stdenv.hostPlatform.isLinux;

        treefmtEval = treefmt-nix.lib.evalModule pkgs {
          projectRootFile = "flake.nix";
          programs.nixfmt.enable = true;
          programs.zig = {
            enable = true;
            package = pkgs.zig_0_16;
          };
        };

        psiMeta = {
          description = "psi coding agent (Zig host with native libghostty-vt)";
          homepage = "https://github.com/siraben/psi-coding-agent";
          license = lib.licenses.mit;
          platforms = lib.platforms.unix;
          mainProgram = "psi";
        };

        # ---- Speed-optimized C / libghostty-vt dependencies ----

        uz801Cflags = "-O3 -mcpu=cortex-a53+crc+nocrypto -mtune=cortex-a53";
        nativeCflags = "-O3";

        libghosttyVtFor =
          {
            zigTarget ? null,
            zigCpu ? null,
          }:
          if zigTarget == null && zigCpu == null then
            pkgs.libghostty-vt
          else
            pkgs.libghostty-vt.overrideAttrs (old: {
              pname = "libghostty-vt-uz801";
              dontFixup = zigTarget != null;
              zigBuildFlags = [
                "--system"
                "${old.deps}"
                "-Dlib-version-string=${old.version}"
                "-Doptimize=ReleaseFast"
                "-Dapp-runtime=none"
                "-Demit-lib-vt=true"
                "-Dsimd=true"
              ]
              ++ lib.optionals (zigTarget != null) [ "-Dtarget=${zigTarget}" ]
              ++ lib.optionals (zigCpu != null) [ "-Dcpu=${zigCpu}" ];
            });

        mbedtlsSpeedFor =
          {
            p,
            cflags ? nativeCflags,
          }:
          p.mbedtls.overrideAttrs (old: {
            cmakeFlags = (old.cmakeFlags or [ ]) ++ [
              "-DENABLE_PROGRAMS=OFF"
              "-DENABLE_TESTING=OFF"
            ];
            postConfigure = "";
            env = (old.env or { }) // {
              NIX_CFLAGS_COMPILE = "${old.env.NIX_CFLAGS_COMPILE or ""} ${cflags}";
            };
          });

        curlSpeedWithMbedtls =
          {
            p,
            cflags ? nativeCflags,
          }:
          let
            mbedtls = mbedtlsSpeedFor { inherit p cflags; };
          in
          (p.curl.override {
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
            (old: {
              configureFlags = p.lib.remove "--without-ssl" old.configureFlags ++ [
                "--with-mbedtls=${p.lib.getDev mbedtls}"
                "--with-ca-bundle=${p.cacert}/etc/ssl/certs/ca-bundle.crt"
              ];
              propagatedBuildInputs = (old.propagatedBuildInputs or [ ]) ++ [ mbedtls ];
              nativeCheckInputs = p.lib.remove p.openssl (old.nativeCheckInputs or [ ]);
              env = (old.env or { }) // {
                NIX_CFLAGS_COMPILE = "${old.env.NIX_CFLAGS_COMPILE or ""} ${cflags}";
              };
            });

        luaStaticSpeedFor =
          {
            p,
            cflags ? nativeCflags,
          }:
          (p.lua5_5.override { staticOnly = true; }).overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/luaconf.h \
                --replace-fail "#define LUA_ROOT  \"$out/\"" \
                               "#define LUA_ROOT  \"./\""
            '';
            env = (old.env or { }) // {
              NIX_CFLAGS_COMPILE = "${old.env.NIX_CFLAGS_COMPILE or ""} ${cflags}";
            };
          });

        libeditSpeedFor =
          {
            p,
            cflags ? nativeCflags,
          }:
          p.libedit.overrideAttrs (old: {
            env = (old.env or { }) // {
              NIX_CFLAGS_COMPILE = "${old.env.NIX_CFLAGS_COMPILE or ""} ${cflags}";
            };
          });

        # ---- Zig package builder ----

        mkPsiZig =
          {
            targetPkgs,
            cflags ? nativeCflags,
            zigTarget ? null,
            zigCpu ? null,
            optimize ? "ReleaseFast",
            extraMeta ? { },
            runPassthruTests ? true,
          }:
          let
            ghosttyVtPkg = libghosttyVtFor { inherit zigTarget zigCpu; };
            luaPkg = luaStaticSpeedFor {
              p = targetPkgs;
              inherit cflags;
            };
            mbedtlsPkg = mbedtlsSpeedFor {
              p = targetPkgs;
              inherit cflags;
            };
            curlPkg = curlSpeedWithMbedtls {
              p = targetPkgs;
              inherit cflags;
            };
            editPkg = libeditSpeedFor {
              p = targetPkgs;
              inherit cflags;
            };
            isCross = zigTarget != null;
            psiHelpers = pkgs.callPackage ./nix/with-plugins.nix { };
            runtimeLibPath = lib.makeLibraryPath (
              [
                curlPkg
                mbedtlsPkg
                editPkg
                targetPkgs.ncurses
              ]
              ++ lib.optionals targetPkgs.stdenv.hostPlatform.isLinux [ targetPkgs.glibc ]
            );
            gitRev = self.shortRev or self.dirtyShortRev or "unknown";

            unwrapped = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
              pname = "psi";
              version = "0.4.0";
              src = ./.;

              nativeBuildInputs = [
                pkgs.zig_0_16
              ]
              ++ lib.optionals isLinux [ pkgs.patchelf ];

              dontConfigure = true;
              dontFixup = isCross;

              buildPhase = ''
                runHook preBuild
                export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
                export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
                mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"

                ghostty_inc="${lib.getDev ghosttyVtPkg}/include"
                if [ ! -d "$ghostty_inc" ]; then
                  ghostty_inc="${ghosttyVtPkg}/include"
                fi
                zig build \
                  --prefix "$out" \
                  -Doptimize=${optimize} \
                  ${lib.optionalString (zigTarget != null) "-Dtarget=${zigTarget}"} \
                  ${lib.optionalString (zigCpu != null) "-Dcpu=${zigCpu}"} \
                  -Dversion="${finalAttrs.version}" \
                  -Dgit-commit="${gitRev}" \
                  -Dlua-boot-file="$out/share/psi/boot.lua" \
                  -Dca-bundle-file="${targetPkgs.cacert}/etc/ssl/certs/ca-bundle.crt" \
                  -Dghostty-vt-include="$ghostty_inc" \
                  -Dghostty-vt-static-lib="${lib.getDev ghosttyVtPkg}/lib/libghostty-vt.a" \
                  -Dlua-include="${lib.getDev luaPkg}/include" \
                  -Dlua-static-lib="${lib.getLib luaPkg}/lib/liblua.a" \
                  -Dcurl-include="${lib.getDev curlPkg}/include" \
                  -Dcurl-lib-dir="${lib.getLib curlPkg}/lib" \
                  -Dedit-include="${lib.getDev editPkg}/include" \
                  -Dedit-lib-dir="${lib.getLib editPkg}/lib"
                runHook postBuild
              '';

              installPhase = ''
                runHook preInstall
                mkdir -p "$out/share/psi" "$out/share/man/man1"
                cp lua/boot.lua "$out/share/psi/boot.lua"
                cp -r lua/psi "$out/share/psi/psi"
                cp psi.1 "$out/share/man/man1/psi.1"

                ${lib.optionalString isLinux ''
                  patchelf \
                    --set-interpreter "${targetPkgs.glibc}/lib/${
                      if targetPkgs.stdenv.hostPlatform.isAarch64 then "ld-linux-aarch64.so.1" else "ld-linux-x86-64.so.2"
                    }" \
                    --set-rpath "${runtimeLibPath}" \
                    "$out/bin/psi"
                ''}
                runHook postInstall
              '';

              passthru = lib.optionalAttrs (runPassthruTests && !isCross) {
                tests =
                  let
                    pkgPlugin = pkgs.runCommand "psi-test-pkg-plugin" { } ''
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
                      ((psiHelpers.addWithPlugins finalAttrs.finalPackage).withPlugins [
                        pkgPlugin
                      ]).withPlugins
                        [ ./nix/test-plugin.lua ];
                    wrappedWithEnv = psiHelpers.wrapPsi {
                      package = wrapped;
                      modules = [ { extraEnv.PSI_TEST_MARKER = "module-env-ok"; } ];
                    };
                  in
                  {
                    version = pkgs.runCommand "${finalAttrs.pname}-version" { } ''
                      ${finalAttrs.finalPackage}/bin/psi --version > "$out"
                    '';
                    with-plugins = pkgs.runCommand "${finalAttrs.pname}-with-plugins-test" { } ''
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
                  };
              };

              meta = psiMeta // extraMeta;
            });
          in
          if isCross then unwrapped else psiHelpers.addWithPlugins unwrapped;

        # UZ801 target packages: cross-compiled from x86_64-linux or native on aarch64-linux.
        uz801Packages = lib.optionalAttrs isLinux (
          let
            uz801TargetPkgs = if system == "aarch64-linux" then pkgs else pkgs.pkgsCross.aarch64-multiplatform;
          in
          {
            psi-uz801 = mkPsiZig {
              targetPkgs = uz801TargetPkgs;
              cflags = uz801Cflags;
              zigTarget = if system == "aarch64-linux" then null else "aarch64-linux-gnu";
              zigCpu = "cortex_a53+crc-crypto";
              optimize = "ReleaseFast";
              runPassthruTests = system == "aarch64-linux";
              extraMeta = {
                description = "psi coding agent tuned for Yiming UZ801 MSM8916 Cortex-A53 r0p0 (fp+asimd+crc32, no crypto)";
                platforms = [
                  "x86_64-linux"
                  "aarch64-linux"
                ];
              };
            };
          }
        );

        devGhosttyVt = pkgs.libghostty-vt;
        devLua = luaStaticSpeedFor { p = pkgs; };
        devCurl = curlSpeedWithMbedtls { p = pkgs; };
        devEdit = libeditSpeedFor { p = pkgs; };
        devMbedtls = mbedtlsSpeedFor { p = pkgs; };
        devRuntimeLibPath = lib.makeLibraryPath (
          [
            devCurl
            devMbedtls
            devEdit
            pkgs.ncurses
          ]
          ++ lib.optionals isLinux [ pkgs.glibc ]
        );

        benchNativeHelper = pkgs.writeShellApplication {
          name = "psi-build-native";
          runtimeInputs = [
            pkgs.zig_0_16
            pkgs.gcc
            pkgs.gnumake
            pkgs.gnutar
            pkgs.gzip
            pkgs.coreutils
            pkgs.patchelf
          ];
          text = ''
            set -euo pipefail
            export NIX_ENFORCE_NO_NATIVE=0
            out_dir="''${1:-zig-out-native}"
            lua_build_dir="''${TMPDIR:-/tmp}/psi-lua-native-build"
            mkdir -p "$lua_build_dir"
            if [ ! -f "$lua_build_dir/liblua.a" ]; then
              rm -rf "$lua_build_dir/src"
              mkdir -p "$lua_build_dir/src"
              if [ -d "${pkgs.lua5_5.src}" ]; then
                cp -r "${pkgs.lua5_5.src}/." "$lua_build_dir/src/"
              else
                tar -xf "${pkgs.lua5_5.src}" --strip-components=1 -C "$lua_build_dir/src"
              fi
              chmod -R u+w "$lua_build_dir/src"
              make -C "$lua_build_dir/src/src" -j"$(nproc)" \
                CC="gcc" \
                MYCFLAGS="-O3 -march=native -mtune=native -DLUA_USE_LINUX" \
                liblua.a
              cp "$lua_build_dir/src/src/liblua.a" "$lua_build_dir/liblua.a"
            fi
            zig build \
              --prefix "$out_dir" \
              -Doptimize=ReleaseFast \
              -Dcpu=native \
              -Dca-bundle-file="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt" \
              -Dghostty-vt-include="${lib.getDev devGhosttyVt}/include" \
              -Dghostty-vt-static-lib="${lib.getDev devGhosttyVt}/lib/libghostty-vt.a" \
              -Dlua-include="${lib.getDev devLua}/include" \
              -Dlua-static-lib="$lua_build_dir/liblua.a" \
              -Dcurl-include="${lib.getDev devCurl}/include" \
              -Dcurl-lib-dir="${lib.getLib devCurl}/lib" \
              -Dedit-include="${lib.getDev devEdit}/include" \
              -Dedit-lib-dir="${lib.getLib devEdit}/lib"
            ${lib.optionalString isLinux ''
              patchelf \
                --set-interpreter "${pkgs.glibc}/lib/${
                  if pkgs.stdenv.hostPlatform.isAarch64 then "ld-linux-aarch64.so.1" else "ld-linux-x86-64.so.2"
                }" \
                --set-rpath "${devRuntimeLibPath}" \
                "$out_dir/bin/psi"
            ''}
            echo "Built native -Dcpu=native / -march=native binary at: $out_dir/bin/psi"
          '';
        };
        luacheckBin = pkgs.writeShellApplication {
          name = "luacheck";
          text = ''exec ${pkgs.lua54Packages.luacheck}/bin/luacheck "$@"'';
        };
      in
      {
        formatter = treefmtEval.config.build.wrapper;

        checks = {
          formatting = treefmtEval.config.build.check self;
        };

        packages = {
          psi = mkPsiZig { targetPkgs = pkgs; };
          default = self.packages.${system}.psi;
        }
        // uz801Packages;

        devShells.default = pkgs.mkShell {
          packages = [
            pkgs.zig_0_16
            pkgs.pkg-config
            pkgs.fd
            pkgs.ripgrep
            pkgs.file
            pkgs.binutils
            pkgs.stylua
            luacheckBin
            (pkgs.python3.withPackages (ps: [
              ps.pexpect
              ps.pyte
              ps.pytest
            ]))
            benchNativeHelper
            devGhosttyVt
            devLua
            devCurl
            devEdit
          ];

          shellHook = ''
            export PSI_LUA_BOOT_FILE="$PWD/lua/boot.lua"
            export PSI_CA_BUNDLE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
            export PSI_ZIG_DEP_FLAGS="-Dca-bundle-file=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt -Dghostty-vt-include=${lib.getDev devGhosttyVt}/include -Dghostty-vt-static-lib=${lib.getDev devGhosttyVt}/lib/libghostty-vt.a -Dlua-include=${lib.getDev devLua}/include -Dlua-static-lib=${lib.getLib devLua}/lib/liblua.a -Dcurl-include=${lib.getDev devCurl}/include -Dcurl-lib-dir=${lib.getLib devCurl}/lib -Dedit-include=${lib.getDev devEdit}/include -Dedit-lib-dir=${lib.getLib devEdit}/lib"
          '';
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
