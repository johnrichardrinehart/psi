{
  description = "psi coding agent (Goose host + Clang Cross-TU Full LTO + libghostty-vt + Lua 5.5)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    goose-src = {
      url = "github:aardappel/goose/077df1a159cb386b1d1edcacd81b59ba2790997a";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      treefmt-nix,
      goose-src,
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
        isLinux = pkgs.stdenv.hostPlatform.isLinux;

        goosePkg = pkgs.callPackage ./nix/goose.nix { inherit goose-src; };

        # ---- Formatting (treefmt-nix) ------------------------------------

        treefmtEval = treefmt-nix.lib.evalModule pkgs {
          projectRootFile = "flake.nix";
          programs.clang-format.enable = true;
          programs.nixfmt.enable = true;
          settings.formatter.goose-format = {
            command = "${goosePkg}/bin/goose";
            options = [ "format" ];
            includes = [ "*.goose" ];
          };
        };

        # ---- Clang + LLD Full LTO Stdenv ---------------------------------

        mkLtoStdenv =
          p:
          p.stdenvAdapters.overrideCC p.llvmPackages.stdenv (
            p.llvmPackages.stdenv.cc.override {
              bintools = p.buildPackages.llvmPackages.bintools;
            }
          );

        # ---- curl with mbedTLS (lazily dlopen'd at runtime) --------------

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
              propagatedBuildInputs = old.propagatedBuildInputs ++ [ mbedtls ];
              nativeCheckInputs = p.lib.remove p.openssl (old.nativeCheckInputs or [ ]);
            });

        # ---- libghostty-vt (static, ReleaseFast + SIMD) ------------------

        libghosttyVtNative = pkgs.libghostty-vt;

        libghosttyVtUz801 = pkgs.libghostty-vt.overrideAttrs (
          finalAttrs: _prevAttrs: {
            pname = "libghostty-vt-uz801";
            dontStrip = true;
            zigBuildFlags = [
              "--system"
              "${finalAttrs.deps}"
              "-Dlib-version-string=${finalAttrs.version}"
              "-Dtarget=aarch64-linux-gnu"
              "-Dcpu=cortex_a53+crc-crypto"
              "-Doptimize=ReleaseFast"
              "-Dapp-runtime=none"
              "-Demit-lib-vt=true"
              "-Dsimd=true"
            ];
          }
        );

        # ---- Common metadata ---------------------------------------------

        psiMeta = {
          description = "psi coding agent (Goose host with native libghostty-vt)";
          homepage = "https://github.com/siraben/psi-coding-agent";
          license = lib.licenses.mit;
          maintainers = with lib.maintainers; [ siraben ];
          platforms = lib.platforms.unix;
          mainProgram = "psi";
        };

        # ---- Deterministic offline PGO training script -------------------

        pgoTrainLua = ''
          local ok_ver = psi.version()
          assert(type(ok_ver) == "string")
          local info = psi.runtime_info()
          assert(info["ghostty-vt"] == true)

          -- 1. JSON encode / decode / preserve / session index
          local obj = {
            type = "message",
            timestamp = "2026-12-09T12:00:00Z",
            id = "sess-pgo-0001",
            role = "assistant",
            content = {
              { type = "text", text = "Hello \"world\"\nLine 2\twith\\escapes and unicode: 界 🚀 क्ष" },
              { type = "tool_use", id = "call_1", name = "read", input = { path = "src/goose/main.goose", offset = 0, limit = 100 } },
            },
            usage = { input_tokens = 12345, output_tokens = 678, cache_read = 9000, cost = 0.0125 },
            flags = { true, false, psi.json_null },
          }
          local encoded = ""
          for i = 1, 250 do
            obj.usage.output_tokens = i
            encoded = psi.json_encode(obj)
            local dec = psi.json_decode(encoded)
            assert(dec.type == "message")
            local dec_p = psi.json_decode(encoded, true)
            assert(dec_p.timestamp == "2026-12-09T12:00:00Z")
            local ok, typ, ts = psi._json_session_index(encoded)
            assert(ok and typ == "message" and ts == "2026-12-09T12:00:00Z")
          end

          -- 2. TUI text width, strip ANSI, pad, byte index, wrap (SGR ;/: + OSC 8 + UTF-8)
          local samples = {
            "Plain ASCII line with enough words to exercise fast paths across several 16-byte chunks.",
            "\27[38;2;120;200;255m\27[4:3mColored curly-underlined\27[4:0m text with \27]8;;https://example.com\7hyperlink\27]8;;\7 and resets\27[0m.",
            "Mixed UTF-8: café résumé 日本語テスト 👩‍💻 🇺🇸 क्ष क्ष्ण \27[1;31mbold red\27[0m tail.",
          }
          for _ = 1, 150 do
            for _, s in ipairs(samples) do
              local w = psi.tui_text_visible_width(s)
              local stripped = psi.tui_text_strip_ansi(s)
              assert(#stripped > 0 and w > 0)
              local idx = psi.tui_text_byte_index_for_width(s, 24)
              assert(idx > 0)
              local padded = psi.tui_text_pad_line(s, 100)
              assert(#padded >= #s)
              local wrapped = psi.tui_text_wrap_ansi(s, 36)
              assert(#wrapped >= 1)
              local wrapped_p = psi.tui_text_wrap_ansi(s, 36, { preserve_whitespace = true })
              assert(#wrapped_p >= 1)
            end
          end

          -- 3. Markdown streaming
          local md = psi.markdown.new_stream()
          local md_chunk = "# Heading\n\nSome **bold** and `inline code` text.\n\n```lua\nlocal x = 42\nprint(x)\n```\n\n- item one\n- item two\n"
          for _ = 1, 60 do
            md:feed(md_chunk)
            md:flush()
          end

          -- 4. Session append / save / load / token estimate
          local tmp_dir = os.getenv("PSI_PGO_WORK")
          local sess_path = tmp_dir .. "/pgo-session.jsonl"
          psi.session_clear()
          for i = 1, 40 do
            psi.session.append_user("Question #" .. i .. " with some prompt content for token estimation.")
            psi.session.append_assistant("Answer #" .. i .. " with detailed explanation and code.")
          end
          assert(psi.session_token_estimate_from(1) > 0)
          assert(psi.session_keep_recent_by_tokens(200) > 0)
          assert(psi.session.save(sess_path))
          psi.session_clear()
          assert(psi.session.load(sess_path))
          assert(psi.session_message_count() >= 40)

          -- 5. read_file_slice + ls tool (list_dir + file_type)
          local big_path = tmp_dir .. "/big-lines.txt"
          local lines = {}
          for i = 1, 2000 do
            lines[i] = string.format("line %04d: the quick brown fox jumps over the lazy dog", i)
          end
          assert(psi.file_write(big_path, table.concat(lines, "\n") .. "\n"))
          for off = 0, 1800, 200 do
            local sl = psi.read_file_slice(big_path, off, 120, 65536)
            assert(sl and sl.total_lines == 2000)
          end
          -- 6. TUI chrome layout + fragmented SSE + Lua VM arithmetic loop
          local tui_st = require("psi.tui_status")
          local tui_lay = require("psi.tui_layout")
          local status_arg = psi.json_encode({ width = 80, model = "claude-sonnet-4-5", provider = "anthropic", tokens = 12345, cost = 0.12, cwd = "/tmp" })
          local input_arg = psi.json_encode({ width = 80, height = 24, text = "PGO training prompt text for input layout.", cursor = 16 })
          for _ = 1, 80 do
            local s = tui_st.status_bar(status_arg)
            local g = tui_lay.geometry(80, 24)
            local l = tui_lay.input_layout(input_arg)
            assert(s and g and l)
          end
          local sp = require("psi.stream_parser")
          local sse_p = sp.sse_parser()
          local sse_seen = 0
          for _ = 1, 20 do
            sp.push_sse(sse_p, "event: delta\ndata: {\"text\":\"hello\"}\n\n", {
              multi_data = true,
              on_event = function(_, d) if psi.json_decode(d) then sse_seen = sse_seen + 1 end end,
            })
          end
          assert(sse_seen == 20)
          local vm_acc = 0
          for i = 1, 150000 do
            vm_acc = vm_acc + (i * 3) % 97
          end
          assert(vm_acc > 0)
          local ls_res = psi.tool_call("ls", { path = tmp_dir })
          assert(type(ls_res) == "table")
          return "pgo-train-ok"
        '';

        # ---- Package builder (Goose -> C + Clang Cross-TU Full LTO + PGO) --

        mkPsi =
          {
            p,
            pname ? "psi",
            ghosttyVt ? libghosttyVtNative,
            targetCpuFlags ? "",
            targetLdFlags ? "",
            enablePgo ? true,
            extraMeta ? { },
          }:
          let
            stdenv = mkLtoStdenv p;
            isCross = stdenv.buildPlatform != stdenv.hostPlatform;
            canExec = stdenv.buildPlatform.canExecute stdenv.hostPlatform;
            doPgo = enablePgo && canExec;
            curlPkg = curlWithMbedtls p;
            hostStdenv = mkLtoStdenv pkgs;
            hostCC = "${hostStdenv.cc}/bin/clang";
            hostLuac = "${pkgs.lua5_5}/bin/luac";
            luaPlatformFlag = if stdenv.hostPlatform.isDarwin then "-DLUA_USE_MACOSX" else "-DLUA_USE_LINUX";
            libcurlSoName = if stdenv.hostPlatform.isDarwin then "libcurl.4.dylib" else "libcurl.so.4";
            libcurlBakedPath = "${lib.getLib curlPkg}/lib/${libcurlSoName}";
            psiHelpers = p.callPackage ./nix/with-plugins.nix { };

            unwrapped = stdenv.mkDerivation (finalAttrs: {
              inherit pname;
              version = "0.4.0";
              src = ./.;

              nativeBuildInputs = [
                goosePkg
                pkgs.gnumake
                pkgs.pkg-config
                pkgs.lua5_5
                pkgs.llvmPackages.llvm
              ];

              depsBuildBuild = [ hostStdenv.cc ];

              buildInputs = [
                curlPkg
                ghosttyVt
              ];

              enableParallelBuilding = true;
              strictDeps = true;

              stripAllList = [ "bin" ];

              buildPhase = ''
                runHook preBuild

                lua_src_tar="${p.lua5_5.src}"
                cc_bin="${stdenv.cc.targetPrefix}clang"
                ar_bin="${pkgs.llvmPackages.llvm}/bin/llvm-ar"
                ranlib_bin="${pkgs.llvmPackages.llvm}/bin/llvm-ranlib"

                build_lua_lto() {
                  local out_dir="$1"
                  local extra_cflags="$2"
                  rm -rf "$out_dir"
                  mkdir -p "$out_dir"
                  tar -xzf "$lua_src_tar" -C "$out_dir" --strip-components=1
                  substituteInPlace "$out_dir/src/luaconf.h" \
                    --replace-fail '#define LUA_ROOT	"/usr/local/"' \
                                   '#define LUA_ROOT	"./"'
                  make -C "$out_dir/src" -j"$NIX_BUILD_CORES" liblua.a \
                    CC="$cc_bin -std=gnu99" \
                    AR="$ar_bin rcu" \
                    RANLIB="$ranlib_bin" \
                    SYSCFLAGS="${luaPlatformFlag} -DMINSTRTABSIZE=4096 -fPIC" \
                    MYCFLAGS="-O3 -flto=full ${targetCpuFlags} $extra_cflags"
                }

                common_make_flags=(
                  "CC=$cc_bin"
                  "HOST_CC=${hostCC}"
                  "GOOSE=${goosePkg}/bin/goose"
                  "LUAC=${hostLuac}"
                  "LTO=1"
                  "PKG_CONFIG=pkg-config"
                  "LUA_BOOT_FILE="
                  "CA_BUNDLE_FILE=${p.cacert}/etc/ssl/certs/ca-bundle.crt"
                  "LIBCURL_PATH=${libcurlBakedPath}"
                  "PSI_CFLAGS_CURL=-I${lib.getDev curlPkg}/include"
                  "PSI_LIBS_CURL="
                  "PSI_CFLAGS_GHOSTTY_VT=-I${lib.getDev ghosttyVt}/include"
                  "PSI_LIBS_GHOSTTY_VT=${lib.getDev ghosttyVt}/lib/libghostty-vt.a"
                  "GIT_COMMIT=${self.shortRev or "dirty"}"
                )

                ${
                  if doPgo then
                    ''
                      echo "=== PGO Stage 1: instrumented Clang Full LTO build (Goose + Lua 5.5) ==="
                      pgo_dir="$TMPDIR/pgo"
                      mkdir -p "$pgo_dir/work" "$pgo_dir/home" "$pgo_dir/config" "$pgo_dir/state" "$pgo_dir/cache"

                      build_lua_lto "$TMPDIR/lua-pgo1" "-fprofile-instr-generate"

                      make -j"$NIX_BUILD_CORES" \
                        "''${common_make_flags[@]}" \
                        BUILD_DIR=build-pgo1 \
                        "PSI_CFLAGS_LUA=-I$TMPDIR/lua-pgo1/src" \
                        "PSI_LIBS_LUA=$TMPDIR/lua-pgo1/src/liblua.a" \
                        "CFLAGS=-O3 -fprofile-instr-generate ${targetCpuFlags}" \
                        "LDFLAGS=-fprofile-instr-generate ${targetLdFlags}"

                      echo "=== PGO Training: offline deterministic workload ==="
                      cat > "$pgo_dir/train.lua" <<'EOF_PGO_TRAIN'
                      ${pgoTrainLua}
                      EOF_PGO_TRAIN

                      (
                        export LLVM_PROFILE_FILE="$pgo_dir/psi-%p.profraw"
                        export HOME="$pgo_dir/home"
                        export XDG_CONFIG_HOME="$pgo_dir/config"
                        export XDG_STATE_HOME="$pgo_dir/state"
                        export XDG_CACHE_HOME="$pgo_dir/cache"
                        export PSI_PGO_WORK="$pgo_dir/work"
                        export TERM="xterm-256color"

                        for _ in 1 2 3 4 5; do
                          ./build-pgo1/psi --version >/dev/null
                        done
                        for _ in 1 2 3 4 5 6 7 8 9 10; do
                          ./build-pgo1/psi --no-extensions --no-prompt-templates --no-context-files --no-trust \
                            --eval 'return 1' >/dev/null
                        done
                        train_out="$(./build-pgo1/psi --no-extensions --no-prompt-templates --no-context-files --no-trust \
                          --eval "return dofile('$pgo_dir/train.lua')")"
                        test "$train_out" = "pgo-train-ok"
                      )

                      profraw_count=$(ls -1 "$pgo_dir"/*.profraw 2>/dev/null | wc -l)
                      echo "PGO training emitted $profraw_count profraw file(s)"
                      test "$profraw_count" -gt 0
                      llvm-profdata merge -o "$pgo_dir/psi.profdata" "$pgo_dir"/*.profraw
                      test -s "$pgo_dir/psi.profdata"

                      echo "=== PGO Stage 2: profile-guided Clang Full LTO build (Goose + Lua 5.5) ==="
                      pgo_use_flags="-fprofile-instr-use=$pgo_dir/psi.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date"
                      build_lua_lto "$TMPDIR/lua-final" "$pgo_use_flags"

                      make -j"$NIX_BUILD_CORES" \
                        "''${common_make_flags[@]}" \
                        BUILD_DIR=build \
                        "PSI_CFLAGS_LUA=-I$TMPDIR/lua-final/src" \
                        "PSI_LIBS_LUA=$TMPDIR/lua-final/src/liblua.a" \
                        "CFLAGS=-O3 $pgo_use_flags ${targetCpuFlags}" \
                        "LDFLAGS=${targetLdFlags}"
                    ''
                  else
                    ''
                      echo "=== Clang Full LTO build (Goose + Lua 5.5) ==="
                      build_lua_lto "$TMPDIR/lua-final" ""

                      make -j"$NIX_BUILD_CORES" \
                        "''${common_make_flags[@]}" \
                        BUILD_DIR=build \
                        "PSI_CFLAGS_LUA=-I$TMPDIR/lua-final/src" \
                        "PSI_LIBS_LUA=$TMPDIR/lua-final/src/liblua.a" \
                        "CFLAGS=-O3 ${targetCpuFlags}" \
                        "LDFLAGS=${targetLdFlags}"
                    ''
                }

                runHook postBuild
              '';

              installPhase = ''
                runHook preInstall
                install -d "$out/bin" "$out/share/psi/psi" "$out/share/man/man1"
                install -m 755 build/psi "$out/bin/psi"
                install -m 644 lua/boot.lua "$out/share/psi/boot.lua"
                (cd lua && find psi -type d -exec install -d "$out/share/psi/{}" \;)
                (cd lua && find psi -type f -name '*.lua' -exec install -m 644 {} "$out/share/psi/{}" \;)
                install -m 644 psi.1 "$out/share/man/man1/psi.1"
                runHook postInstall
              '';

              disallowedReferences = [ ];

              passthru =
                lib.optionalAttrs canExec {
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
                }
                // {
                  inherit isCross doPgo;
                };

              meta = psiMeta // extraMeta;
            });
          in
          psiHelpers.addWithPlugins unwrapped;

        # ---- Yiming UZ801 target (MSM8916 Cortex-A53 r0p0, NO crypto) ----

        uz801CpuFlags = "-mcpu=cortex-a53+crc+nocrypto -mtune=cortex-a53 -mfix-cortex-a53-835769";
        uz801LdFlags = "-mcpu=cortex-a53+crc+nocrypto -Wl,--fix-cortex-a53-843419";

        pkgsAarch64 = if system == "aarch64-linux" then pkgs else pkgs.pkgsCross.aarch64-multiplatform;

        linuxOnlyPackages = lib.optionalAttrs isLinux {
          psi-uz801 = mkPsi {
            p = pkgsAarch64;
            pname = "psi-uz801";
            ghosttyVt = libghosttyVtUz801;
            targetCpuFlags = uz801CpuFlags;
            targetLdFlags = uz801LdFlags;
            enablePgo = true;
            extraMeta = {
              description = "psi coding agent tuned for Yiming UZ801 (ARM Cortex-A53 r0p0, nocrypto)";
              platforms = [
                "x86_64-linux"
                "aarch64-linux"
              ];
            };
          };
        };

        # ---- Native local dev build helper -------------------------------

        devLtoStdenv = mkLtoStdenv pkgs;
        devCurl = curlWithMbedtls pkgs;

        psiBuildNative = pkgs.writeShellApplication {
          name = "psi-build-native";
          runtimeInputs = [
            devLtoStdenv.cc
            goosePkg
            pkgs.gnumake
            pkgs.pkg-config
            pkgs.lua5_5
          ];
          text = ''
            set -euo pipefail
            exec make -j"$(nproc)" \
              CC="${devLtoStdenv.cc}/bin/clang" \
              HOST_CC="${devLtoStdenv.cc}/bin/clang" \
              GOOSE="${goosePkg}/bin/goose" \
              LUAC="${pkgs.lua5_5}/bin/luac" \
              LTO=1 \
              CFLAGS="-O3 -march=native" \
              CA_BUNDLE_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt" \
              LIBCURL_PATH="${lib.getLib devCurl}/lib/libcurl${
                if pkgs.stdenv.hostPlatform.isDarwin then ".4.dylib" else ".so.4"
              }" \
              PSI_CFLAGS_CURL="-I${lib.getDev devCurl}/include" \
              PSI_LIBS_CURL="" \
              PSI_CFLAGS_GHOSTTY_VT="-I${lib.getDev libghosttyVtNative}/include" \
              PSI_LIBS_GHOSTTY_VT="${lib.getDev libghosttyVtNative}/lib/libghostty-vt.a" \
              "$@"
          '';
        };
      in
      {
        formatter = treefmtEval.config.build.wrapper;

        checks = {
          formatting = treefmtEval.config.build.check self;
        };

        packages = {
          psi = mkPsi { p = pkgs; };
          default = self.packages.${system}.psi;
          goose = goosePkg;
        }
        // linuxOnlyPackages;

        devShells.default = pkgs.mkShell.override { stdenv = devLtoStdenv; } {
          packages = [
            goosePkg
            pkgs.gnumake
            pkgs.pkg-config
            pkgs.lua5_5
            libghosttyVtNative
            devCurl
            pkgs.clang-tools
            pkgs.llvmPackages.llvm
            pkgs.nixfmt
            pkgs.fd
            pkgs.ripgrep
            pkgs.stylua
            pkgs.lua54Packages.luacheck
            psiBuildNative
            (pkgs.python3.withPackages (ps: [
              ps.pexpect
              ps.pyte
              ps.pytest
            ]))
          ]
          ++ lib.optionals isLinux [
            pkgs.gdb
            pkgs.valgrind
          ];

          shellHook = ''
            export PSI_LUA_BOOT_FILE="$PWD/lua/boot.lua"
            export GOOSE="${goosePkg}/bin/goose"
            export LIBCURL_PATH="${lib.getLib devCurl}/lib/libcurl${
              if pkgs.stdenv.hostPlatform.isDarwin then ".4.dylib" else ".so.4"
            }"
            export PSI_CFLAGS_CURL="-I${lib.getDev devCurl}/include"
            export PSI_LIBS_CURL=""
            export PSI_CFLAGS_GHOSTTY_VT="-I${lib.getDev libghosttyVtNative}/include"
            export PSI_LIBS_GHOSTTY_VT="${lib.getDev libghosttyVtNative}/lib/libghostty-vt.a"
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
