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

        # Unpacked Lua 5.5 source tree compiled directly inside Zig's Clang toolchain
        # so Lua inherits exact target/CPU flags and participates in cross-TU LLVM LTO.
        luaSrcDir = pkgs.runCommand "lua-5.5-src" { } ''
          mkdir -p "$out"
          tar -xf "${pkgs.lua5_5.src}" --strip-components=1 -C "$out"
        '';

        libghosttyVtFor =
          {
            isCross ? false,
            zigTarget ? null,
            zigCpu ? null,
          }:
          if !isCross && zigCpu == null then
            pkgs.libghostty-vt
          else
            pkgs.libghostty-vt.overrideAttrs (old: {
              pname = "libghostty-vt-uz801";
              dontFixup = isCross;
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

        defaultZigTargetFor =
          targetPkgs:
          if targetPkgs.stdenv.hostPlatform.isLinux then
            if targetPkgs.stdenv.hostPlatform.isAarch64 then
              "aarch64-linux-gnu.2.38"
            else if targetPkgs.stdenv.hostPlatform.isx86_64 then
              "x86_64-linux-gnu.2.38"
            else
              null
          else
            null;

        # ---- Zig package builder ----

        mkPsiZig =
          {
            targetPkgs,
            cflags ? nativeCflags,
            isCross ? false,
            zigTarget ? defaultZigTargetFor targetPkgs,
            zigCpu ? null,
            optimize ? "ReleaseFast",
            enablePgo ? false,
            extraMeta ? { },
            runPassthruTests ? true,
          }:
          let
            doPgo = enablePgo && !isCross && isLinux;
            ghosttyVtPkg = libghosttyVtFor {
              inherit isCross zigCpu;
              zigTarget = if isCross then "aarch64-linux-gnu" else null;
            };
            curlPkg = curlSpeedWithMbedtls {
              p = targetPkgs;
              inherit cflags;
            };
            curlSoname = "${lib.getLib curlPkg}/lib/${
              if targetPkgs.stdenv.hostPlatform.isDarwin then "libcurl.4.dylib" else "libcurl.so.4"
            }";
            psiHelpers = pkgs.callPackage ./nix/with-plugins.nix { };
            runtimeLibPath = lib.makeLibraryPath (
              lib.optionals targetPkgs.stdenv.hostPlatform.isLinux [ targetPkgs.glibc ]
            );
            gitRev = self.shortRev or self.dirtyShortRev or "unknown";
            elfInterp = "${targetPkgs.glibc}/lib/${
              if targetPkgs.stdenv.hostPlatform.isAarch64 then "ld-linux-aarch64.so.1" else "ld-linux-x86-64.so.2"
            }";

            unwrapped = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
              pname = "psi";
              version = "0.4.0";
              src = ./.;

              nativeBuildInputs = [
                pkgs.zig_0_16
                pkgs.lua5_5
              ]
              ++ lib.optionals isLinux [ pkgs.patchelf ]
              ++ lib.optionals doPgo [ pkgs.llvmPackages_21.llvm ];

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

                common_flags=(
                  -Doptimize=${optimize}
                  ${lib.optionalString (zigTarget != null) "-Dtarget=${zigTarget}"}
                  ${lib.optionalString (zigCpu != null) "-Dcpu=${zigCpu}"}
                  -Dversion="${finalAttrs.version}"
                  -Dgit-commit="${gitRev}"
                  -Dlua-boot-file=""
                  -Dca-bundle-file="${targetPkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
                  -Dluac="${pkgs.lua5_5}/bin/luac"
                  -Dlua-src="${luaSrcDir}/src"
                  -Dghostty-vt-include="$ghostty_inc"
                  -Dghostty-vt-static-lib="${lib.getDev ghosttyVtPkg}/lib/libghostty-vt.a"
                  -Dcurl-include="${lib.getDev curlPkg}/include"
                  -Dcurl-soname="${curlSoname}"
                )

                ${
                  if doPgo then
                    ''
                      # ---- Stage 1: instrumented build for LLVM PGO profile collection ----
                      shopt -s nullglob
                      pgo_rt_candidates=("${pkgs.llvmPackages_21.compiler-rt}"/lib/linux/libclang_rt.profile-*.a)
                      pgo_rt_lib="''${pgo_rt_candidates[0]:-}"
                      test -n "$pgo_rt_lib"
                      pgo_builtins_candidates=("${pkgs.llvmPackages_21.compiler-rt}"/lib/linux/libclang_rt.builtins-*.a)
                      pgo_builtins_lib="''${pgo_builtins_candidates[0]:-}"
                      test -n "$pgo_builtins_lib"
                      pgo_stage1="$TMPDIR/pgo-stage1"
                      pgo_raw="$TMPDIR/pgo-raw"
                      pgo_home="$TMPDIR/pgo-home"
                      mkdir -p "$pgo_raw" "$pgo_home"

                      zig build \
                        --prefix "$pgo_stage1" \
                        -Dlto=false \
                        -Dlua-pgo-generate="$pgo_raw" \
                        -Dpgo-rt-lib="$pgo_rt_lib" \
                        -Dpgo-builtins-lib="$pgo_builtins_lib" \
                        "''${common_flags[@]}"

                      patchelf \
                        --set-interpreter "${elfInterp}" \
                        --set-rpath "${runtimeLibPath}" \
                        "$pgo_stage1/bin/psi"

                      # ---- Train on deterministic offline workload ----
                      export HOME="$pgo_home"
                      export XDG_CONFIG_HOME="$pgo_home/config"
                      export XDG_STATE_HOME="$pgo_home/state"
                      export XDG_CACHE_HOME="$pgo_home/cache"
                      mkdir -p "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
                      export LLVM_PROFILE_FILE="$pgo_raw/psi-%p-%m.profraw"

                      "$pgo_stage1/bin/psi" --version >/dev/null
                      "$pgo_stage1/bin/psi" --no-extensions --eval 'return 1' >/dev/null

                      "$pgo_stage1/bin/psi" --no-extensions --eval '
                        local obj = { id = "msg_pgo", role = "assistant", content = {}, meta = { ok = true, n = 42.5 } }
                        for i = 1, 20 do
                          obj.content[i] = { type = "text", text = "hello world " .. i .. " \n\t\"" }
                        end
                        for i = 1, 1000 do
                          local s = psi.json_encode(obj)
                          local d = psi.json_decode(s)
                          assert(#d.content == 20)
                        end
                        local line = "\27[38;2;255;128;0mHello \27]8;;https://example.com\7World\27]8;;\7 中文字体 😀 क्ष्ण " .. string.rep("abcde ", 40) .. "\27[0m"
                        for i = 1, 400 do
                          local w = psi.tui_text_visible_width(line)
                          local st = psi.tui_text_strip_ansi(line)
                          local bi = psi.tui_text_byte_index_for_width(line, 40)
                          local wr = psi.tui_text_wrap_ansi(line, 40)
                          assert(w > 0 and #st > 0 and bi > 0 and #wr > 1)
                        end
                        local md_mod = require("psi.tui_components.markdown")
                        if md_mod and md_mod.new then
                          local md = md_mod.new("# Heading\n\nSome **bold** and `code`.\n\n```lua\nlocal x = 1 + 2\n```\n")
                          for i = 1, 40 do
                            md:set_text("# Heading " .. i .. "\n\nStreaming **markdown** paragraph " .. string.rep("word ", 20) .. "\n```zig\nconst a: u32 = 42;\n```\n")
                            md:render(80)
                          end
                        end
                        local tmp_file = psi.tempfile_path("pgo-slice-")
                        local lines = {}
                        for i = 1, 3000 do lines[i] = "line " .. i .. " sample content for slice scanning" end
                        psi.file_write(tmp_file, table.concat(lines, "\n") .. "\n")
                        for off = 0, 2000, 500 do
                          local sl = psi.read_file_slice(tmp_file, off, 200)
                          assert(sl and sl.total_lines == 3000)
                        end
                        local sess_file = psi.tempfile_path("pgo-sess-")
                        local rows = {}
                        for i = 1, 200 do
                          psi.session_append("user", "prompt " .. i .. " " .. string.rep("tok ", 10))
                          psi.session_append("assistant", "reply " .. i .. " " .. string.rep("ans ", 10))
                          rows[i] = psi.json_encode({ type = "message", timestamp = "2026-12-02T00:00:00Z", id = i })
                        end
                        psi.file_write(sess_file, table.concat(rows, "\n") .. "\n")
                        for i = 1, 200 do
                          local ok, t, ts = psi._json_session_index(rows[i])
                          assert(ok and t == "message" and ts ~= nil)
                        end
                        assert(psi.session_keep_recent_by_tokens(200) >= 0)
                        return "pgo-train-ok"
                      ' >/dev/null

                      shopt -s nullglob
                      profraw_files=("$pgo_raw"/*.profraw)
                      echo "PGO collected ''${#profraw_files[@]} profraw profile(s)"
                      test "''${#profraw_files[@]}" -gt 0
                      llvm-profdata merge -output="$TMPDIR/lua.profdata" "''${profraw_files[@]}"

                      # ---- Stage 2: PGO + full cross-TU LLVM LTO ----
                      zig build \
                        --prefix "$out" \
                        -Dlto=true \
                        -Dlua-pgo-use="$TMPDIR/lua.profdata" \
                        "''${common_flags[@]}"
                    ''
                  else
                    ''
                      zig build \
                        --prefix "$out" \
                        -Dlto=true \
                        "''${common_flags[@]}"
                    ''
                }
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
                    --set-interpreter "${elfInterp}" \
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

        # UZ801 target packages: cross-compiled from x86_64-linux or natively built
        # on aarch64-linux (always pinned to cortex_a53+crc-crypto, never native).
        # Native aarch64-linux builds also run two-stage LLVM PGO + cross-TU LTO.
        uz801Packages = lib.optionalAttrs isLinux (
          let
            isCrossUz801 = system != "aarch64-linux";
            uz801TargetPkgs = if isCrossUz801 then pkgs.pkgsCross.aarch64-multiplatform else pkgs;
          in
          {
            psi-uz801 = mkPsiZig {
              targetPkgs = uz801TargetPkgs;
              cflags = uz801Cflags;
              isCross = isCrossUz801;
              zigTarget = "aarch64-linux-gnu.2.38";
              zigCpu = "cortex_a53+crc-crypto";
              optimize = "ReleaseFast";
              enablePgo = !isCrossUz801;
              runPassthruTests = !isCrossUz801;
              extraMeta = {
                description = "psi coding agent tuned for Yiming UZ801 MSM8916 Cortex-A53 r0p0 (fp+asimd+crc32, no crypto)";
                platforms = [
                  "x86_64-linux"
                  "aarch64-linux"
                ];
              };
            };
            psi-pgo = mkPsiZig {
              targetPkgs = pkgs;
              enablePgo = true;
              extraMeta = {
                description = "psi coding agent (ReleaseFast + two-stage LLVM PGO + cross-TU LTO)";
              };
            };
          }
        );

        devGhosttyVt = pkgs.libghostty-vt;
        devCurl = curlSpeedWithMbedtls { p = pkgs; };
        devCurlSoname = "${lib.getLib devCurl}/lib/${
          if pkgs.stdenv.hostPlatform.isDarwin then "libcurl.4.dylib" else "libcurl.so.4"
        }";
        devRuntimeLibPath = lib.makeLibraryPath (lib.optionals isLinux [ pkgs.glibc ]);

        benchNativeHelper = pkgs.writeShellApplication {
          name = "psi-build-native";
          runtimeInputs = [
            pkgs.zig_0_16
            pkgs.lua5_5
            pkgs.patchelf
          ];
          text = ''
            set -euo pipefail
            out_dir="''${1:-zig-out-native}"
            zig build \
              --prefix "$out_dir" \
              -Doptimize=ReleaseFast \
              -Dlto=true \
              -Dcpu=native \
              ${lib.optionalString (defaultZigTargetFor pkgs != null) "-Dtarget=${defaultZigTargetFor pkgs}"} \
              -Dlua-boot-file="" \
              -Dca-bundle-file="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt" \
              -Dluac="${pkgs.lua5_5}/bin/luac" \
              -Dlua-src="${luaSrcDir}/src" \
              -Dghostty-vt-include="${lib.getDev devGhosttyVt}/include" \
              -Dghostty-vt-static-lib="${lib.getDev devGhosttyVt}/lib/libghostty-vt.a" \
              -Dcurl-include="${lib.getDev devCurl}/include" \
              -Dcurl-soname="${devCurlSoname}"
            ${lib.optionalString isLinux ''
              patchelf \
                --set-interpreter "${pkgs.glibc}/lib/${
                  if pkgs.stdenv.hostPlatform.isAarch64 then "ld-linux-aarch64.so.1" else "ld-linux-x86-64.so.2"
                }" \
                --set-rpath "${devRuntimeLibPath}" \
                "$out_dir/bin/psi"
            ''}
            echo "Built native -Dcpu=native + LTO + precompiled bytecode binary at: $out_dir/bin/psi"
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
            pkgs.lua5_5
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
            devCurl
          ];

          shellHook = ''
            export PSI_LUA_BOOT_FILE="$PWD/lua/boot.lua"
            export PSI_CA_BUNDLE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
            export PSI_ZIG_DEP_FLAGS="-Dca-bundle-file=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt -Dluac=${pkgs.lua5_5}/bin/luac -Dlua-src=${luaSrcDir}/src -Dghostty-vt-include=${lib.getDev devGhosttyVt}/include -Dghostty-vt-static-lib=${lib.getDev devGhosttyVt}/lib/libghostty-vt.a -Dcurl-include=${lib.getDev devCurl}/include -Dcurl-soname=${devCurlSoname}"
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
