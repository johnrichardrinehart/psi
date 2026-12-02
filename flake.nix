{
  description = "psi coding agent";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Cosmopolitan cross-compiler set (siraben/cosmopkgs). Provides:
    #   - pkgs.cosmocc
    #   - pkgsCosmo       — single-arch cross stdenv (host's native arch)
    #   - pkgsCosmoFat    — fat APE cross stdenv (x86_64 + aarch64)
    #   - pkgsCosmoAarch64
    nixpkgs-cosmo.url = "github:siraben/nixpkgs/siraben/cosmopkgs";

    filnix.url = "github:mbrock/filnix";
    sbomnix.url = "github:tiiuae/sbomnix";
    sirabenOverlay.url = "github:siraben/overlay";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-cosmo,
      filnix,
      sbomnix,
      sirabenOverlay,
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
        inherit (pkgs) lib;

        pkgs = import nixpkgs {
          inherit system;
          config.allowUnfreePredicate = pkg: builtins.elem (nixpkgs.lib.getName pkg) [ "compcert" ];
        };

        isLinux = pkgs.stdenv.hostPlatform.isLinux;
        cosmoBase = if isLinux then import nixpkgs-cosmo { inherit system; } else null;

        # ---- Common metadata --------------------------------------------

        psiMeta = {
          description = "psi coding agent";
          homepage = "https://github.com/siraben/psi-coding-agent";
          license = lib.licenses.mit;
          maintainers = with lib.maintainers; [ siraben ];
          platforms = lib.platforms.unix;
          mainProgram = "psi";
        };

        isX86_64Linux = system == "x86_64-linux";

        # ---- curl with mbedTLS ------------------------------------------

        mbedtlsLibOnly =
          p:
          p.mbedtls.overrideAttrs (old: {
            cmakeFlags = (old.cmakeFlags or [ ]) ++ [
              "-DENABLE_PROGRAMS=OFF"
              "-DENABLE_TESTING=OFF"
            ];
            postConfigure = "";
          });

        curlWithMbedtls =
          p:
          let
            mbedtls = mbedtlsLibOnly p;
          in
          (p.curl.override {
            brotliSupport = false;
            http2Support = false;
            opensslSupport = false;
            idnSupport = false;
            http3Support = false; # mbedTLS does not support curl's QUIC backend.
            pslSupport = false;
            scpSupport = false; # libssh2 pulls OpenSSL back into the closure.
            gssSupport = false; # Kerberos pulls OpenSSL back into the closure.
            zstdSupport = false;
          }).overrideAttrs
            (old: {
              configureFlags = p.lib.remove "--without-ssl" old.configureFlags ++ [
                "--with-mbedtls=${p.lib.getDev mbedtls}"
                "--with-ca-bundle=${p.cacert}/etc/ssl/certs/ca-bundle.crt"
              ];
              propagatedBuildInputs = old.propagatedBuildInputs ++ [ mbedtls ];
              nativeCheckInputs = p.lib.remove p.openssl (old.nativeCheckInputs or [ ]);
            });

        luaFor = p: p.lua5_5;
        staticLuaFor =
          p:
          (p.lua5_5.override { staticOnly = true; }).overrideAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/luaconf.h \
                --replace-fail "#define LUA_ROOT  \"$out/\"" \
                               "#define LUA_ROOT  \"./\""
            '';
          });

        # ---- Shared dependency sets -------------------------------------

        buildDeps =
          {
            p,
            curlPkg ? curlWithMbedtls p,
            luaPkg ? luaFor p,
          }:
          [
            p.argtable
            p.cjson
            curlPkg
            p.libedit
            luaPkg
            p.zlib
          ];

        buildTools = [
          pkgs.gnumake
          pkgs.pkg-config
        ];

        devShellHook = ''
          export PSI_LUA_BOOT_FILE="$PWD/lua/boot.lua"
          export HOST_CFLAGS_ZLIB="-I${pkgs.zlib.dev}/include"
          export HOST_LIBS_ZLIB="-L${pkgs.zlib.out}/lib -lz"
        '';

        # ---- Helpers ----------------------------------------------------

        mkApp =
          {
            name,
            description,
            extraInputs ? [ ],
            text,
          }:
          let
            script = pkgs.writeShellApplication {
              inherit name text;
              runtimeInputs = buildTools ++ buildDeps { p = pkgs; } ++ extraInputs;
            };
          in
          {
            type = "app";
            program = "${script}/bin/${name}";
            meta.description = description;
          };

        # ---- Package builder --------------------------------------------

        mkPsi =
          {
            p,
            stdenv ? p.stdenv,
            static ? false,
            extraMakeFlags ? [ ],
            extraNativeBuildInputs ? [ ],
            deps ? buildDeps { inherit p; },
            hardeningDisable ? [ ],
            extraMeta ? { },
          }:
          let
            isCross = stdenv.buildPlatform != stdenv.hostPlatform;
            hostCC = "${pkgs.stdenv.cc}/bin/cc";
            psiHelpers = p.callPackage ./nix/with-plugins.nix { };
            unwrapped = stdenv.mkDerivation (finalAttrs: {
              pname = "psi";
              version = "0.4.0";
              src = ./.;

              nativeBuildInputs = buildTools ++ extraNativeBuildInputs;

              # Build-platform deps for the embed helper.
              depsBuildBuild = [ pkgs.stdenv.cc ] ++ lib.optionals isCross [ pkgs.zlib ];

              buildInputs = deps;

              enableParallelBuilding = true;
              strictDeps = true;
              inherit hardeningDisable;

              makeFlags = [
                "CC=${stdenv.cc.targetPrefix}cc"
                "HOST_CC=${hostCC}"
                "PKG_CONFIG=pkg-config"
                "CA_BUNDLE_FILE=${p.cacert}/etc/ssl/certs/ca-bundle.crt"
                "LUA_BOOT_FILE=$(out)/share/psi/boot.lua"
              ]
              ++ lib.optionals static [ "STATIC=1" ]
              ++ extraMakeFlags;

              installFlags = [ "PREFIX=$(out)" ];

              # Default nix strip on bin/ is --strip-debug, which leaves
              # .symtab/.strtab intact (~300 KB on the static musl builds).
              # --strip-all drops those too.
              stripAllList = [ "bin" ];

              # Keep the host embed helper on build-platform zlib.
              preBuild = lib.optionalString isCross ''
                makeFlagsArray+=(
                  "HOST_CFLAGS_ZLIB=-I${pkgs.zlib.dev}/include"
                  "HOST_LIBS_ZLIB=-L${pkgs.zlib.out}/lib -lz"
                )
              '';

              passthru = lib.optionalAttrs (stdenv.buildPlatform.canExecute stdenv.hostPlatform) {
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
                      ${finalAttrs.finalPackage}/bin/psi --version > $out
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

              postFixup = lib.optionalString static ''
                rm -f "$out/nix-support/propagated-build-inputs"
                rmdir --ignore-fail-on-non-empty "$out/nix-support" 2>/dev/null || true
              '';

              meta = psiMeta // extraMeta;
            });
          in
          psiHelpers.addWithPlugins unwrapped;

        # ---- cosmocc helper ---------------------------------------------

        mkCosmoVariant =
          {
            pkgsCosmo,
            stripDebug ? true,
          }:
          let
            cosmoHardening = [
              "fortify"
              "fortify3"
              "stackprotector"
              "pic"
            ];

            mbedtlsPatched = pkgsCosmo.mbedtls.overrideAttrs (old: {
              hardeningDisable = (old.hardeningDisable or [ ]) ++ cosmoHardening;
              env = (old.env or { }) // {
                NIX_CFLAGS_COMPILE = (old.env.NIX_CFLAGS_COMPILE or "") + " -Wno-error";
              };
              cmakeFlags = (old.cmakeFlags or [ ]) ++ [
                "-DCMAKE_C_FLAGS=-Wno-error"
                "-DENABLE_TESTING=OFF"
                "-DENABLE_PROGRAMS=OFF"
                "-DUSE_SHARED_MBEDTLS_LIBRARY=OFF"
                "-DUSE_STATIC_MBEDTLS_LIBRARY=ON"
              ];
              postConfigure = "";
            });

            curlMbedtls =
              (pkgsCosmo.curl.override {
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
                  configureFlags = pkgsCosmo.lib.remove "--without-ssl" old.configureFlags ++ [
                    "--with-mbedtls=${pkgsCosmo.lib.getDev mbedtlsPatched}"
                  ];
                  propagatedBuildInputs = old.propagatedBuildInputs ++ [ mbedtlsPatched ];
                  nativeCheckInputs = pkgsCosmo.lib.remove pkgsCosmo.openssl (old.nativeCheckInputs or [ ]);
                  hardeningDisable = (old.hardeningDisable or [ ]) ++ cosmoHardening;
                  env = (old.env or { }) // {
                    NIX_CFLAGS_COMPILE = (old.env.NIX_CFLAGS_COMPILE or "") + " -Wno-error";
                  };
                });

            cjsonPatched = pkgsCosmo.cjson.overrideAttrs (old: {
              hardeningDisable = (old.hardeningDisable or [ ]) ++ [ "stackprotector" ];
              cmakeFlags = (old.cmakeFlags or [ ]) ++ [
                "-DENABLE_CJSON_TEST=OFF"
                "-DENABLE_CUSTOM_COMPILER_FLAGS=OFF"
              ];
            });
          in
          pkgsCosmo.callPackage ./nix/psi-cosmocc.nix {
            lua = staticLuaFor pkgsCosmo;
            curl = curlMbedtls;
            cacert = pkgsCosmo.cacert;
            cjson = cjsonPatched;
            openssl = null;
            mbedtls = mbedtlsPatched;
            buildCC = pkgs.stdenv.cc;
            buildZlib = pkgs.zlib;
            inherit stripDebug;
          };

        # ---- Optional Linux-only variants -----------------------------

        linuxOnlyPackages = lib.optionalAttrs isLinux {
          psi-static =
            let
              p = pkgs.pkgsStatic;
            in
            mkPsi {
              inherit p;
              static = true;
              deps = buildDeps {
                inherit p;
                luaPkg = staticLuaFor p;
              };
              extraMeta = {
                platforms = [
                  "x86_64-linux"
                  "aarch64-linux"
                ];
              };
            };

          psi-static-riscv64 =
            let
              p = pkgs.pkgsCross.riscv64-musl.pkgsStatic;
            in
            mkPsi {
              inherit p;
              static = true;
              deps = buildDeps {
                inherit p;
                luaPkg = staticLuaFor p;
              };
              extraMeta = {
                platforms = [ "riscv64-linux" ];
              };
            };

          psi-cosmocc = mkCosmoVariant { pkgsCosmo = cosmoBase.pkgsCosmo; };
          psi-cosmocc-fat = mkCosmoVariant {
            pkgsCosmo = cosmoBase.pkgsCosmoFat;
            stripDebug = false;
          };
        };

        # ---- Optional x86-only variants -------------------------------

        x86OnlyPackages = lib.optionalAttrs isX86_64Linux (
          let
            gcc46 = pkgs.wrapCCWith {
              cc = pkgs.minimal-bootstrap.gcc46;
              isGNU = true;
            };
            luaC89 = (luaFor pkgs).overrideAttrs (old: {
              postPatch = (old.postPatch or "") + ''
                substituteInPlace src/luaconf.h \
                  --replace-fail "#define LUA_C89_NUMBERS		0" \
                                 "#define LUA_C89_NUMBERS		1"
              '';
              postInstall = (old.postInstall or "") + ''
                substituteInPlace "$out/lib/pkgconfig/lua.pc" \
                  --replace-fail "Cflags: -I$out/include" \
                                 "Cflags: -I$out/include -DLUA_C89_NUMBERS=1"
                for pc in "$out"/lib/pkgconfig/lua*.pc; do
                  if [ "$(basename "$pc")" != lua.pc ]; then
                    rm -f "$pc"
                    ln -s lua.pc "$pc"
                  fi
                done
              '';
            });
          in
          {
            psi-i686 = mkPsi {
              p = pkgs.pkgsi686Linux;
              extraMeta = {
                platforms = [
                  "i686-linux"
                  "x86_64-linux"
                ];
              };
            };

            psi-static-i686 =
              let
                p = pkgs.pkgsi686Linux.pkgsStatic;
              in
              mkPsi {
                inherit p;
                static = true;
                deps = buildDeps {
                  inherit p;
                  luaPkg = staticLuaFor p;
                };
                extraMeta = {
                  platforms = [
                    "i686-linux"
                    "x86_64-linux"
                  ];
                };
              };

            psi-tcc = mkPsi {
              p = pkgs;
              extraNativeBuildInputs = [
                pkgs.gcc
                pkgs.tinycc
              ];
              extraMakeFlags = [
                "CC=tcc"
                "HOST_CC=cc"
                "STRICT_CFLAGS="
                "RPATH_LDFLAGS=$(LOCAL_RPATH_LDFLAGS)"
              ];
              extraMeta = {
                platforms = [
                  "x86_64-linux"
                  "i686-linux"
                ];
              };
            };

            psi-gcc46 = mkPsi {
              p = pkgs;
              deps = buildDeps {
                p = pkgs;
                luaPkg = luaC89;
              };
              extraNativeBuildInputs = [ gcc46 ];
              extraMakeFlags = [ "CC=${gcc46}/bin/cc" ];
              hardeningDisable = [ "all" ];
              extraMeta = {
                platforms = [ "x86_64-linux" ];
              };
            };

            psi-compcert = mkPsi {
              p = pkgs;
              extraNativeBuildInputs = [
                pkgs.gcc
                pkgs.compcert
              ];
              extraMakeFlags = [
                "CC=ccomp"
                "HOST_CC=cc"
                "STRICT_CFLAGS="
                "DEPFLAGS="
              ];
              extraMeta = {
                platforms = [ "x86_64-linux" ];
              };
            };

            psi-filc = psiFilc;
          }
        );

        psiFilc =
          let
            pkgsFilc = filnix.legacyPackages.${system}.pkgsFilc;
            filcLua55 = pkgsFilc.lua5_4.overrideAttrs (old: {
              version = "5.5.0";
              src = pkgsFilc.fetchurl {
                url = "https://www.lua.org/ftp/lua-5.5.0.tar.gz";
                hash = "sha256-V8zDK7vQBcq3W8xSREBSU1r2kXiduiuQFtXFBkDWiz0=";
              };
              makeFlags = [
                "INSTALL_TOP=$(out)"
                "INSTALL_MAN=$(out)/share/man/man1"
                "R=5.5.0"
                "V=5.5"
                "PLAT=linux"
                "CC=${pkgsFilc.stdenv.cc.targetPrefix}cc"
                "RANLIB=${pkgsFilc.stdenv.cc.targetPrefix}ranlib"
                "MYLIBS="
                "LDFLAGS=-fPIC"
              ];
            });
          in
          (mkPsi {
            p = pkgsFilc;
            deps = buildDeps {
              p = pkgsFilc;
              curlPkg = pkgsFilc.curl;
              luaPkg = filcLua55;
            };
            extraNativeBuildInputs = [ pkgs.makeWrapper ];
            extraMeta = {
              platforms = [ "x86_64-linux" ];
            };
          }).overrideAttrs
            (old: {
              postFixup = (old.postFixup or "") + ''
                wrapProgram $out/bin/psi \
                  --set SSL_CERT_FILE "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
              '';
            });

        # Nixpkgs restricts roc's meta.platforms to x86_64-linux. Use cached
        # pkgs.roc on x86_64-linux, and use the official prebuilt alpha4
        # (exact same d73ea10 commit) linux_arm64 release binary on
        # aarch64-linux so native aarch64 builds run in seconds without
        # rebuilding Rust/LLVM/Zig from source.
        rocPkg =
          if system == "x86_64-linux" then
            pkgs.roc
          else if system == "aarch64-linux" then
            pkgs.stdenv.mkDerivation {
              pname = "roc";
              version = "0-alpha4";
              src = pkgs.fetchurl {
                url = "https://github.com/roc-lang/roc/releases/download/alpha4-rolling/roc-linux_arm64-alpha4-rolling.tar.gz";
                hash = "sha256-lVWOK1VkufKxn7Ka199EDU73Fj3qVx/805QJ72eOzM8=";
              };
              dontBuild = true;
              dontStrip = true;
              nativeBuildInputs = [
                pkgs.autoPatchelfHook
                pkgs.makeBinaryWrapper
              ];
              buildInputs = [
                pkgs.glibc.out
                (lib.getLib pkgs.ncurses)
                pkgs.stdenv.cc.cc.lib
                (lib.getLib pkgs.zlib)
                (lib.getLib pkgs.zstd)
              ];
              installPhase = ''
                runHook preInstall
                mkdir -p "$out/bin" "$out/lib"
                install -m 755 roc "$out/bin/roc"
                if [ -d lib ]; then
                  cp -r lib/. "$out/lib/"
                fi
                runHook postInstall
              '';
              postInstall = ''
                wrapProgram "$out/bin/roc" \
                  --set NIX_GLIBC_PATH "${pkgs.glibc.out}/lib" \
                  --set NIX_LIBGCC_S_PATH "${pkgs.stdenv.cc.cc.lib}/lib" \
                  --prefix PATH : "${lib.makeBinPath [ pkgs.stdenv.cc ]}"
              '';
              meta = {
                description = "Fast, friendly, functional programming language (alpha4 aarch64 binary)";
                mainProgram = "roc";
                homepage = "https://www.roc-lang.org/";
                license = lib.licenses.upl;
                platforms = [ "aarch64-linux" ];
              };
            }
          else
            (pkgs.callPackage "${nixpkgs}/pkgs/by-name/ro/roc/package.nix" { }).overrideAttrs (old: {
              nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [
                pkgs.writableTmpDirAsHomeHook
              ];
              preBuild = (old.preBuild or "") + ''
                export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
                export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
              '';
              doCheck = false;
              meta = old.meta // {
                platforms = lib.platforms.linux;
              };
            });

        # ---- treefmt-nix ------------------------------------------------

        treefmtEval = treefmt-nix.lib.evalModule pkgs {
          projectRootFile = "flake.nix";
          programs = {
            nixfmt.enable = true;
            clang-format.enable = true;
            stylua.enable = true;
          };
          settings.formatter = {
            roc = {
              command = "${rocPkg}/bin/roc";
              options = [ "format" ];
              includes = [ "roc/**/*.roc" ];
            };
            clang-format.includes = lib.mkForce [
              "host/*.c"
              "host/*.h"
              "include/**/*.h"
              "scripts/*.c"
              "src/**/*.c"
            ];
            stylua.includes = lib.mkForce [ "lua/**/*.lua" ];
          };
        };

        # ---- Roc + thin C platform host package builder -----------------

        rocTargetFor =
          stdenv:
          let
            hp = stdenv.hostPlatform;
          in
          if hp.isLinux && hp.isx86_64 then
            "linux-x64"
          else if hp.isLinux && hp.isAarch64 then
            "linux-arm64"
          else if hp.isDarwin && hp.isx86_64 then
            "macos-x64"
          else if hp.isDarwin && hp.isAarch64 then
            "macos-arm64"
          else
            "linux-x64";

        staticSpeedLuaFor =
          {
            p,
            extraCflags ? "-O3 -flto=auto -ffat-lto-objects -ffunction-sections -fdata-sections",
          }:
          (staticLuaFor p).overrideAttrs (old: {
            NIX_CFLAGS_COMPILE = (old.NIX_CFLAGS_COMPILE or "") + " " + extraCflags;
          });

        rocBuildDeps =
          {
            p,
            curlPkg ? curlWithMbedtls p,
            luaPkg ? staticSpeedLuaFor { inherit p; },
            vtPkg ? p.libghostty-vt,
            ghosttyVt ? true,
          }:
          [
            p.cjson
            curlPkg
            p.libedit
            luaPkg
            p.zlib
          ]
          ++ lib.optionals ghosttyVt [ vtPkg ];

        mkPsiRoc =
          {
            p,
            rocOptFlag ? "--optimize",
            ghosttyVt ? true,
            staticGhosttyVt ? true,
            lazyCurl ? true,
            enablePgo ? false,
            cpuFlags ? "",
            extraCflags ? ("-O3 -flto=auto" + lib.optionalString (cpuFlags != "") " ${cpuFlags}"),
            extraLdflags ? "-flto=auto",
            curlPkg ? curlWithMbedtls p,
            luaPkg ? staticSpeedLuaFor { inherit p; },
            vtPkg ? p.libghostty-vt,
            extraMeta ? { },
          }:
          let
            isCross = p.stdenv.buildPlatform != p.stdenv.hostPlatform;
            usePgo = enablePgo && (p.stdenv.buildPlatform.canExecute p.stdenv.hostPlatform);
            psiHelpers = p.callPackage ./nix/with-plugins.nix { };
            hostCC = "${pkgs.stdenv.cc}/bin/cc";
            hostLuac = "${pkgs.lua5_5}/bin/luac";
            rocTarget = rocTargetFor p.stdenv;
            rocMakeFlags = [
              "-f"
              "roc.mk"
              "CC=${p.stdenv.cc.targetPrefix}cc"
              "HOST_CC=${hostCC}"
              "ROC=${rocPkg}/bin/roc"
              "LUAC=${hostLuac}"
              "PKG_CONFIG=pkg-config"
              "ROC_OPT_FLAG=${rocOptFlag}"
              "ROC_TARGET=${rocTarget}"
              "GHOSTTY_VT=${if ghosttyVt then "1" else "0"}"
              "STATIC_GHOSTTY_VT=${if staticGhosttyVt then "1" else "0"}"
              "LAZY_CURL=${if lazyCurl then "1" else "0"}"
              "LIBCURL_PATH=${lib.getLib curlPkg}/lib/libcurl.so.4"
              "CA_BUNDLE_FILE=${p.cacert}/etc/ssl/certs/ca-bundle.crt"
              "LUA_BOOT_FILE="
              "GIT_COMMIT=${self.shortRev or "dirty"}"
            ];
            unwrapped = p.stdenv.mkDerivation (
              finalAttrs:
              {
                pname = "psi";
                version = "0.4.0";
                src = ./.;

                nativeBuildInputs = buildTools ++ [
                  rocPkg
                  pkgs.lua5_5
                ];
                depsBuildBuild = [ pkgs.stdenv.cc ] ++ lib.optionals isCross [ pkgs.zlib ];
                buildInputs = rocBuildDeps {
                  inherit
                    p
                    curlPkg
                    ghosttyVt
                    luaPkg
                    vtPkg
                    ;
                };

                enableParallelBuilding = true;
                strictDeps = true;

                makeFlags = rocMakeFlags;

                preBuild =
                  lib.optionalString (!usePgo) ''
                    makeFlagsArray+=(
                      "CFLAGS=${extraCflags}"
                      "LDFLAGS=${extraLdflags}"
                    )
                  ''
                  + lib.optionalString isCross ''
                    makeFlagsArray+=(
                      "HOST_CFLAGS_ZLIB=-I${pkgs.zlib.dev}/include"
                      "HOST_LIBS_ZLIB=-L${pkgs.zlib.out}/lib -lz"
                    )
                  '';

                installFlags = [ "PREFIX=$(out)" ];
                stripAllList = [ "bin" ];

                passthru = lib.optionalAttrs (p.stdenv.buildPlatform.canExecute p.stdenv.hostPlatform) {
                  tests =
                    let
                      pkgPlugin = pkgs.runCommand "psi-roc-test-pkg-plugin" { } ''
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
                      version = pkgs.runCommand "${finalAttrs.pname}-roc-version" { } ''
                        ${finalAttrs.finalPackage}/bin/psi --version > $out
                      '';
                      with-plugins = pkgs.runCommand "${finalAttrs.pname}-roc-with-plugins-test" { } ''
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
                      ghostty-vt = pkgs.runCommand "${finalAttrs.pname}-roc-ghostty-vt-test" { } ''
                        set -euo pipefail
                        tmp="$(mktemp -d)"
                        trap 'rm -rf "$tmp"' EXIT
                        export HOME="$tmp/home"
                        export XDG_CONFIG_HOME="$tmp/config"
                        export XDG_STATE_HOME="$tmp/state"
                        export XDG_CACHE_HOME="$tmp/cache"
                        mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"

                        result="$(${finalAttrs.finalPackage}/bin/psi --no-extensions --no-prompt-templates --no-context-files --no-trust --eval '
                          local i = psi.runtime_info()
                          assert(i["host-language"] == "roc", "expected roc host")
                          assert(i["ghostty-vt"] == ${if ghosttyVt then "true" else "false"}, "unexpected ghostty-vt")
                          assert(psi.vt_paste_is_safe("hello") == true)
                          assert(psi.vt_paste_is_safe("a\nb") == false)
                          ${lib.optionalString ghosttyVt ''
                            assert(psi.vt_osc_kind("\27]8;;https://example.com\7") == "hyperlink-start")
                            assert(psi.vt_sgr_info("\27[4:3m").sets_underline == true)
                            assert(psi.vt_screen_text("\27[31mhi\27[0m", 20, 5) == "hi")
                          ''}
                          return "ok"
                        ')"
                        test "$result" = "ok"
                        echo "$result" > "$out"
                      '';
                    };
                };

                meta = psiMeta // extraMeta;
              }
              // lib.optionalAttrs usePgo {
                # Two-stage Profile-Guided Optimization (PGO) for native builds:
                # Stage 1 compiles liblua.a + host/*.c with -fprofile-generate,
                # trains on the deterministic offline workload in scripts/pgo-train.sh,
                # and Stage 2 recompiles both at the exact same object paths with
                # -fprofile-use -fprofile-correction -flto=auto + CPU flags.
                buildPhase = ''
                  runHook preBuild

                  PGO_DIR="$PWD/build-pgo/profdata"
                  LUA_PGO_DIR="$PWD/build-pgo/lua"
                  mkdir -p "$PGO_DIR" "$LUA_PGO_DIR"
                  tar -xf "${p.lua5_5.src}" --strip-components=1 -C "$LUA_PGO_DIR"
                  sed -i 's|#define LUA_ROOT.*|#define LUA_ROOT "./"|' "$LUA_PGO_DIR/src/luaconf.h"

                  BASE_MAKE_FLAGS=(${lib.escapeShellArgs rocMakeFlags})

                  # Pre-build Roc object and embedded Lua/docs tables once.
                  make -j"$NIX_BUILD_CORES" "''${BASE_MAKE_FLAGS[@]}" \
                    build-roc/roc_app.o \
                    build-roc/embedded_lua.c \
                    build-roc/embedded_lua_bc.c \
                    build-roc/embedded_docs.c

                  # Stage 1: instrumented liblua.a + host/*.c (no LTO during instrumentation).
                  STAGE1_CFLAGS="-O3 ${cpuFlags} -fprofile-generate=$PGO_DIR -ffunction-sections -fdata-sections"
                  make -C "$LUA_PGO_DIR/src" -j"$NIX_BUILD_CORES" liblua.a \
                    CC="${p.stdenv.cc.targetPrefix}cc" \
                    AR="${p.stdenv.cc.targetPrefix}ar rcu" \
                    RANLIB="${p.stdenv.cc.targetPrefix}ranlib" \
                    CFLAGS="$STAGE1_CFLAGS -DLUA_USE_LINUX"

                  make -j"$NIX_BUILD_CORES" "''${BASE_MAKE_FLAGS[@]}" \
                    "PSI_CFLAGS_LUA=-I$LUA_PGO_DIR/src" \
                    "PSI_LIBS_LUA=$LUA_PGO_DIR/src/liblua.a" \
                    "CFLAGS=-O3 ${cpuFlags} -fprofile-generate=$PGO_DIR" \
                    "LDFLAGS=-fprofile-generate=$PGO_DIR"

                  # Train Stage 1 binary on the deterministic offline workload.
                  bash ./scripts/pgo-train.sh build-roc/psi "$TMPDIR/pgo-train"

                  gcda_total=$(find "$PGO_DIR" -name '*.gcda' | wc -l)
                  gcda_lua=$(find "$PGO_DIR" -name '*lvm*.gcda' | wc -l)
                  gcda_host=$(find "$PGO_DIR" -name '*vm*.gcda' | wc -l)
                  echo "PGO profiles collected: total=$gcda_total lua_lvm=$gcda_lua host_vm=$gcda_host"
                  test "$gcda_total" -gt 10
                  test "$gcda_lua" -ge 1
                  test "$gcda_host" -ge 1

                  # Stage 2: recompile liblua.a + host/*.c at the exact same object paths
                  # with -fprofile-use -fprofile-correction and full LTO.
                  rm -f "$LUA_PGO_DIR/src"/*.o "$LUA_PGO_DIR/src/liblua.a"
                  find build-roc/host build-roc/src -name '*.o' -delete
                  rm -f build-roc/embedded_*.o build-roc/psi

                  STAGE2_PGO_FLAGS="-fprofile-use=$PGO_DIR -fprofile-correction -Wno-missing-profile"
                  make -C "$LUA_PGO_DIR/src" -j"$NIX_BUILD_CORES" liblua.a \
                    CC="${p.stdenv.cc.targetPrefix}cc" \
                    AR="${p.stdenv.cc.targetPrefix}ar rcu" \
                    RANLIB="${p.stdenv.cc.targetPrefix}ranlib" \
                    CFLAGS="-O3 -flto=auto -ffat-lto-objects -ffunction-sections -fdata-sections ${cpuFlags} $STAGE2_PGO_FLAGS -DLUA_USE_LINUX"

                  make -j"$NIX_BUILD_CORES" "''${BASE_MAKE_FLAGS[@]}" \
                    "PSI_CFLAGS_LUA=-I$LUA_PGO_DIR/src" \
                    "PSI_LIBS_LUA=$LUA_PGO_DIR/src/liblua.a" \
                    "CFLAGS=-O3 -flto=auto ${cpuFlags} $STAGE2_PGO_FLAGS" \
                    "LDFLAGS=-flto=auto $STAGE2_PGO_FLAGS"

                  runHook postBuild
                '';
              }
            );
          in
          psiHelpers.addWithPlugins unwrapped;

        # ---- UZ801 Cortex-A53 r0p0 (+crc, -crypto) tuned package --------
        # Hardware profile from uz801-0 /proc/cpuinfo:
        #   ARM Cortex-A53 r0p0 (fp asimd crc32 cpuid; NO crypto/aes/sha2)
        # Always enforces explicit cortex-a53+crc+nocrypto flags even when built
        # natively on aarch64-linux (e.g. Neoverse-N1), never -march=native.
        # Enables two-stage PGO automatically on native aarch64-linux builds
        # while keeping x86_64-linux cross-builds emulation-free.
        mkPsiUz801 =
          let
            uz801CpuFlags = "-mcpu=cortex-a53+crc+nocrypto -mtune=cortex-a53";
            uz801Cflags = "-O3 -flto=auto ${uz801CpuFlags}";
            uz801LibCflags = "-O3 -flto=auto -ffat-lto-objects -ffunction-sections -fdata-sections ${uz801CpuFlags}";
            pArm = if pkgs.stdenv.hostPlatform.isAarch64 then pkgs else pkgs.pkgsCross.aarch64-multiplatform;
            nativeAarch64 = pArm.stdenv.buildPlatform.canExecute pArm.stdenv.hostPlatform;
            luaUz801 = staticSpeedLuaFor {
              p = pArm;
              extraCflags = uz801LibCflags;
            };
            vtUz801 = pArm.libghostty-vt.overrideAttrs (old: {
              zigBuildFlags =
                map (f: if f == "-Dcpu=baseline" then "-Dcpu=cortex_a53+crc-crypto" else f) (
                  old.zigBuildFlags or [ ]
                )
                ++ [ "-Dtarget=aarch64-linux-gnu" ];
            });
          in
          mkPsiRoc {
            p = pArm;
            rocOptFlag = "--optimize";
            ghosttyVt = true;
            staticGhosttyVt = true;
            lazyCurl = true;
            enablePgo = nativeAarch64;
            cpuFlags = uz801CpuFlags;
            extraCflags = uz801Cflags;
            extraLdflags = "-flto=auto";
            luaPkg = luaUz801;
            vtPkg = vtUz801;
            extraMeta = {
              description = "psi coding agent (Roc host, tuned for UZ801 Cortex-A53 r0p0 +crc -crypto${lib.optionalString nativeAarch64 ", PGO"})";
              platforms = [ "aarch64-linux" ];
            };
          };

      in
      {

        # ---- Packages ---------------------------------------------------

        packages = {
          psi = mkPsiRoc {
            p = pkgs;
            extraCflags = "-O3 -flto=auto";
            extraLdflags = "-flto=auto";
          };
          default = self.packages.${system}.psi;
          psi-roc = self.packages.${system}.psi;
          psi-roc-no-vt = mkPsiRoc {
            p = pkgs;
            ghosttyVt = false;
            extraCflags = "-O3 -flto=auto";
            extraLdflags = "-flto=auto";
          };
          psi-c89 = mkPsi { p = pkgs; };
          psi-gcc = self.packages.${system}.psi-c89;
          # c-ward 0.22.3's printf-compat still uses VaList::arg, removed by
          # Rust 1.98. Reuse the already-pinned cosmo input's older native
          # Rust toolchain until c-ward supports the new API.
          c-ward = (if isLinux then cosmoBase else pkgs).callPackage ./nix/c-ward.nix { };

          psi-clang = mkPsi {
            p = pkgs;
            stdenv = pkgs.clangStdenv;
          };
        }
        // lib.optionalAttrs isLinux {
          psi-pgo = mkPsiRoc {
            p = pkgs;
            enablePgo = true;
          };
          psi-uz801 = mkPsiUz801;
        }
        // linuxOnlyPackages
        // x86OnlyPackages;

        # ---- Formatting & Checks ----------------------------------------

        formatter = treefmtEval.config.build.wrapper;

        checks = {
          formatting = treefmtEval.config.build.check self;
          roc-check = pkgs.runCommand "psi-roc-check" { nativeBuildInputs = [ rocPkg ]; } ''
            cp -r ${./roc} roc
            roc check roc/main.roc
            touch "$out"
          '';
          roc-test = pkgs.runCommand "psi-roc-test" { nativeBuildInputs = [ rocPkg ]; } ''
            cp -r ${./roc} roc
            roc test roc/main.roc
            touch "$out"
          '';
          psi-version = self.packages.${system}.psi.tests.version;
          psi-with-plugins = self.packages.${system}.psi.tests.with-plugins;
          psi-ghostty-vt = self.packages.${system}.psi.tests.ghostty-vt;
        };

        # ---- Apps -------------------------------------------------------

        apps = lib.optionalAttrs isLinux {
          valgrind =
            let
              vgScript = pkgs.writeShellApplication {
                name = "psi-valgrind";
                runtimeInputs = [
                  self.packages.${system}.default
                  pkgs.valgrind
                  pkgs.coreutils
                ];
                text = ''
                  exec ${./tests/valgrind.sh} "$@"
                '';
              };
            in
            {
              type = "app";
              program = "${vgScript}/bin/psi-valgrind";
              meta.description = "Run psi's valgrind harness";
            };

          bench-native = mkApp {
            name = "psi-bench-native";
            description = "Build Roc psi with -O3 -march=native -flto=auto and run benchmarks";
            extraInputs = [
              pkgs.gcc
              pkgs.libghostty-vt
              pkgs.python3
              rocPkg
            ];
            text = ''
              cd "''${PSI_SRC:-$PWD}"
              export NIX_ENFORCE_NO_NATIVE=0
              make -f roc.mk native LIBCURL_PATH="${lib.getLib (curlWithMbedtls pkgs)}/lib/libcurl.so.4" -j"$(nproc)"
              exec python3 tests/bench.py --psi build-roc-native/psi "$@"
            '';
          };

          analyze = mkApp {
            name = "psi-analyze";
            description = "Run psi C static analysis";
            extraInputs = [
              pkgs.cppcheck
              pkgs.gcc
            ];
            text = ''
              cd "''${PSI_SRC:-$PWD}"
              echo "=== cppcheck ==="
              make analyze-cppcheck
              echo "=== gcc -fanalyzer ==="
              make analyze-gcc
            '';
          };

          check-docs = mkApp {
            name = "psi-check-docs";
            description = "Verify @generated:* doc regions match source";
            extraInputs = [
              pkgs.gcc
              pkgs.git
            ];
            text = ''
              cd "''${PSI_SRC:-$PWD}"
              make check-docs
            '';
          };

          scan-build =
            let
              curl = curlWithMbedtls pkgs;
              lua = luaFor pkgs;
            in
            mkApp {
              name = "psi-scan-build";
              description = "Run Clang Static Analyzer";
              extraInputs = [
                pkgs.clang
                pkgs.clang-tools
                pkgs.gcc
                pkgs.scan-build-py
              ];
              text = ''
                cd "''${PSI_SRC:-$PWD}"
                scan_cppflags=(
                  "-isystem" "$(${pkgs.gcc}/bin/gcc -print-file-name=include)"
                  "-isystem" "${pkgs.glibc.dev}/include"
                )
                make_args=(
                  "BUILD_DIR=''${SCAN_BUILD_BUILD_DIR:-build-scan-build}"
                  "analyze-scan-build"
                  "CPPFLAGS=''${scan_cppflags[*]}"
                  "PSI_CFLAGS_LUA=-I${lib.getDev lua}/include"
                  "PSI_LIBS_LUA=-L${lib.getLib lua}/lib -llua"
                  "PSI_CFLAGS_CJSON=-I${lib.getDev pkgs.cjson}/include -I${lib.getDev pkgs.cjson}/include/cjson"
                  "PSI_LIBS_CJSON=-L${lib.getLib pkgs.cjson}/lib -lcjson"
                  "PSI_CFLAGS_CURL=-I${lib.getDev curl}/include"
                  "PSI_LIBS_CURL=-L${lib.getLib curl}/lib -lcurl"
                  "PSI_CFLAGS_ZLIB=-I${lib.getDev pkgs.zlib}/include"
                  "PSI_LIBS_ZLIB=-L${lib.getLib pkgs.zlib}/lib -lz"
                  "PSI_CFLAGS_EDIT=-I${lib.getDev pkgs.libedit}/include -I${lib.getDev pkgs.libedit}/include/editline"
                  "PSI_LIBS_EDIT=-L${lib.getLib pkgs.libedit}/lib -ledit"
                  "PSI_CFLAGS_ARGTABLE=-I${lib.getDev pkgs.argtable}/include"
                  "PSI_LIBS_ARGTABLE=-L${lib.getLib pkgs.argtable}/lib -largtable3"
                  "HOST_CFLAGS_ZLIB=''${scan_cppflags[*]} -I${lib.getDev pkgs.zlib}/include"
                  "HOST_LIBS_ZLIB=-L${lib.getLib pkgs.zlib}/lib -lz"
                )
                make "''${make_args[@]}"
              '';
            };

          lint = mkApp {
            name = "psi-lint";
            description = "Run psi Lua and C lint checks";
            extraInputs = [
              pkgs.cppcheck
              pkgs.gcc
              pkgs.stylua
              pkgs.lua54Packages.luacheck
            ];
            text = ''
              cd "''${PSI_SRC:-$PWD}"
              echo "=== stylua ==="
              stylua --check lua
              echo "=== luacheck ==="
              luacheck lua
              echo "=== c analyze ==="
              make analyze
              echo "=== docs drift ==="
              make check-docs
            '';
          };

          infer =
            let
              curl = curlWithMbedtls pkgs;
              lua = luaFor pkgs;
            in
            mkApp {
              name = "psi-infer";
              description = "Run Infer static analysis";
              extraInputs = [
                sirabenOverlay.packages.${system}.infer
                pkgs.gcc
              ];
              text = ''
                cd "''${PSI_SRC:-$PWD}"
                build_dir="''${INFER_BUILD_DIR:-/tmp/psi-infer-build}"
                results_dir="''${INFER_RESULTS_DIR:-/tmp/psi-infer-out}"
                infer_cppflags=(
                  "-isystem" "$(${pkgs.gcc}/bin/gcc -print-file-name=include)"
                  "-isystem" "${pkgs.glibc.dev}/include"
                )
                make_args=(
                  "BUILD_DIR=$build_dir"
                  "analyze-infer"
                  "CPPFLAGS=''${infer_cppflags[*]}"
                  "PSI_CFLAGS_LUA=-I${lib.getDev lua}/include"
                  "PSI_LIBS_LUA=-L${lib.getLib lua}/lib -llua"
                  "PSI_CFLAGS_CJSON=-I${lib.getDev pkgs.cjson}/include -I${lib.getDev pkgs.cjson}/include/cjson"
                  "PSI_LIBS_CJSON=-L${lib.getLib pkgs.cjson}/lib -lcjson"
                  "PSI_CFLAGS_CURL=-I${lib.getDev curl}/include"
                  "PSI_LIBS_CURL=-L${lib.getLib curl}/lib -lcurl"
                  "PSI_CFLAGS_ZLIB=-I${lib.getDev pkgs.zlib}/include"
                  "PSI_LIBS_ZLIB=-L${lib.getLib pkgs.zlib}/lib -lz"
                  "PSI_CFLAGS_EDIT=-I${lib.getDev pkgs.libedit}/include -I${lib.getDev pkgs.libedit}/include/editline"
                  "PSI_LIBS_EDIT=-L${lib.getLib pkgs.libedit}/lib -ledit"
                  "PSI_CFLAGS_ARGTABLE=-I${lib.getDev pkgs.argtable}/include"
                  "PSI_LIBS_ARGTABLE=-L${lib.getLib pkgs.argtable}/lib -largtable3"
                  "HOST_CFLAGS_ZLIB=''${infer_cppflags[*]} -I${lib.getDev pkgs.zlib}/include"
                  "HOST_LIBS_ZLIB=-L${lib.getLib pkgs.zlib}/lib -lz"
                )
                rm -rf "$build_dir" "$results_dir"
                mkdir -p "$build_dir"
                infer run \
                  --fail-on-issue \
                  --cost \
                  --print-active-checkers \
                  --force-integration make \
                  --results-dir "$results_dir" \
                  -- make "''${make_args[@]}"
              '';
            };

          cc-diversity = mkApp {
            name = "psi-cc-diversity";
            description = "Build psi with GCC, Clang, and TinyCC";
            extraInputs = [
              pkgs.gcc
              pkgs.clang
              pkgs.tinycc
            ];
            text = ''
              cd "''${PSI_SRC:-$PWD}"
              rm -rf build-gcc build-clang build-tcc
              make BUILD_DIR=build-gcc CC=gcc
              make BUILD_DIR=build-clang CC=clang
              make BUILD_DIR=build-tcc CC=tcc HOST_CC=cc STRICT_CFLAGS= "RPATH_LDFLAGS=\$(LOCAL_RPATH_LDFLAGS)"
            '';
          };

          audit-sbom = mkApp {
            name = "psi-audit-sbom";
            description = "Generate and audit runtime SBOM artifacts";
            extraInputs = [
              pkgs.nix
              pkgs.python3
              sbomnix.packages.${system}.sbomnix
            ];
            text = ''
              cd "''${PSI_SRC:-$PWD}"
              exec python3 scripts/sbom-audit.py "$@"
            '';
          };
        };

        # ---- Dev shells -------------------------------------------------

        devShells =
          (lib.optionalAttrs isLinux {
            compcert = pkgs.mkShell {
              packages =
                buildTools
                ++ buildDeps { p = pkgs; }
                ++ [
                  pkgs.compcert
                  pkgs.gcc
                ];
              shellHook = devShellHook;
            };
          })
          // {
            default = pkgs.mkShell {
              packages =
                buildTools
                ++ buildDeps { p = pkgs; }
                ++ [
                  pkgs.clang
                  pkgs.clang-tools
                  pkgs.cppcheck
                  pkgs.fd
                  pkgs.libghostty-vt
                  pkgs.lua54Packages.luacheck
                  pkgs.nixfmt
                  (pkgs.python3.withPackages (ps: [
                    ps.pexpect
                    ps.pyte
                    ps.pytest
                  ]))
                  pkgs.ripgrep
                  rocPkg
                  pkgs.stylua
                  treefmtEval.config.build.wrapper
                ]
                ++ lib.optionals isLinux [
                  pkgs.gdb
                  pkgs.tinycc
                  pkgs.valgrind
                ];
              shellHook = devShellHook;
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
