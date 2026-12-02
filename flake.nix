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

        # Build Lua 5.5 with rustc's exact LLVM/Clang toolchain so C and Rust
        # share one LLVM IR-PGO profile format and llvm-profdata merger.
        luaWithLlvmPgo =
          p: cFlags: pgoCompileFlags: pgoLinkFlags:
          let
            clangStdenv = p.rustc.llvmPackages.stdenv;
            allCFlags = lib.concatStringsSep " " (
              lib.filter (s: s != "") [
                cFlags
                pgoCompileFlags
              ]
            );
            allLdFlags = lib.concatStringsSep " " (
              lib.filter (s: s != "") [
                "-fPIC"
                pgoLinkFlags
              ]
            );
          in
          (p.lua5_5.override { stdenv = clangStdenv; }).overrideAttrs (
            old:
            (appendNixCFlags old allCFlags)
            // {
              makeFlags = map (f: if lib.hasPrefix "LDFLAGS=" f then "LDFLAGS=${allLdFlags}" else f) (
                old.makeFlags or [ ]
              );
              postConfigure = lib.optionalString ((old.postConfigure or null) != null) old.postConfigure + ''
                makeFlagsArray+=("CFLAGS=${allCFlags} -fPIC \$(SYSCFLAGS)")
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

        pgoTrainScript = ''
          local json_obj = {
            id = "msg_01PGO",
            role = "assistant",
            model = "claude-sonnet-4-6",
            usage = { input_tokens = 12345, output_tokens = 6789, cache_read = 54321 },
            content = {},
          }
          for i = 1, 20 do
            json_obj.content[i] = {
              type = "text",
              text = string.rep("Hello world! Unicode: 日本語 🚀 — café naïve. ", 4) .. i,
              meta = { idx = i, ok = true, tags = { "a", "b", "c" } },
            }
          end
          local encoded
          for _ = 1, 400 do
            encoded = psi.json_encode(json_obj)
          end
          for _ = 1, 400 do
            local decoded = psi.json_decode(encoded)
            assert(decoded.id == "msg_01PGO")
          end
          local preserved = psi.json_decode(encoded, true)
          assert(psi.json_encode(preserved) ~= "")

          local ansi_line = "\x1b[1;38;2;255;128;0mHello \x1b[4:3m世界\x1b[4:0m \x1b]8;;https://example.com\x07link 🚀 café\x1b]8;;\x07 "
            .. string.rep("\x1b[32mword\x1b[0m ", 25)
          for _ = 1, 5000 do
            psi.tui_text_visible_width(ansi_line)
            psi.tui_text_strip_ansi(ansi_line)
          end
          for _ = 1, 1500 do
            psi.tui_text_wrap_ansi(ansi_line, 40)
            psi.tui_text_wrap_ansi(ansi_line, 40, true)
            psi.tui_text_pad_line(ansi_line, 60)
          end

          local md = require("psi.markdown")
          local md_lines = {
            "# Heading one two three",
            "This is some **bold text** and *italic* too with `code` spans.",
            "- bullet one with **inline**",
            "- bullet two with [a link](https://example.com)",
            "Regular paragraph continuing onto multiple lines to exercise wrap.",
            "```python",
            "def greet(name):",
            '    return f"hi, {name}"',
            "```",
          }
          for _ = 1, 5000 do
            for _, line in ipairs(md_lines) do
              md.render_line(line, false)
            end
          end

          local s = require("psi.session_manager")
          local ctx = require("psi.context")
          local sess_path = os.getenv("PGO_TMP") .. "/session.jsonl"
          psi.session_set_path(sess_path)
          for i = 1, 150 do
            s.append_user(string.rep("m", 180) .. " " .. i)
          end
          for _ = 1, 10 do
            s.save()
          end
          for t = 1, 10 do
            s.append_user("prompt " .. t)
            s.append_assistant("response " .. t)
            s.save()
            s.append_tool_result("id" .. t, "bash", "output", false)
            s.save()
          end
          for _ = 1, 50 do
            ctx.estimate_context_tokens()
            ctx.keep_recent_messages(20000)
          end

          local slice_path = os.getenv("PGO_TMP") .. "/large.txt"
          local f = assert(io.open(slice_path, "w"))
          for i = 1, 20000 do
            f:write("line ", i, " abcdefghijklmnopqrstuvwxyz\n")
          end
          f:close()
          for _ = 1, 30 do
            psi.read_file_slice(slice_path, 10000, 200)
          end

          local ls_dir = os.getenv("PGO_TMP") .. "/ls_tree"
          psi.mkdir_p(ls_dir)
          for i = 1, 200 do
            psi.file_write(ls_dir .. "/f" .. i, "x")
          end
          for i = 1, 20 do
            psi.mkdir_p(ls_dir .. "/d" .. i)
          end
          require("psi.tools.ls")()
          local registry = require("psi.tool_registry")
          for _ = 1, 15 do
            registry.dispatch("ls", { path = ls_dir, limit = 500 })
          end

          local sp = require("psi.stream_parser")
          local piece = "abcdefghijklmnop"
          local chunks = {}
          for _ = 1, 20 do
            local ev = 'event: delta\ndata: {"text":"' .. string.rep(piece, 40) .. '"}\n\n'
            local pos = 1
            while pos <= #ev do
              chunks[#chunks + 1] = ev:sub(pos, pos + 15)
              pos = pos + 16
            end
          end
          for _ = 1, 5 do
            local parser = sp.sse_parser()
            local opts = {
              multi_data = true,
              on_event = function(_, data)
                pcall(psi.json_decode, data)
              end,
            }
            for _, ch in ipairs(chunks) do
              sp.push_sse(parser, ch, opts)
            end
          end

          local anth = require("psi.providers.anthropic")._test
          for _ = 1, 30 do
            local st = anth.new_state()
            anth.dispatch_sse(st, "content_block_start", {
              index = 0,
              content_block = { type = "text", text = "" },
            }, {})
            for _ = 1, 400 do
              anth.dispatch_sse(st, "content_block_delta", {
                index = 0,
                delta = { type = "text_delta", text = "abcd" },
              }, {})
            end
            anth.state_assistant_text(st)
          end

          local sched = require("psi.sched")
          for _ = 1, 500 do
            local tasks = {}
            for i = 1, 8 do
              tasks[i] = function() return i * i end
            end
            sched.run_all(tasks)
          end
        '';

        mkPsi =
          {
            p ? pkgs,
            pname ? "psi",
            withGhosttyVt ? true,
            staticLua ? true,
            staticGhosttyVt ? true,
            enablePgo ? false,
            cFlags ? defaultCFlags,
            rustFlags ? "",
            zigCpu ? "baseline",
            zigTarget ? null,
            extraMeta ? { },
          }:
          let
            psiHelpers = p.callPackage ./nix/with-plugins.nix { };
            canExecute = p.stdenv.buildPlatform.canExecute p.stdenv.hostPlatform;
            usePgo = enablePgo && canExecute;
            targetZlib = zlibWithFlags p cFlags;
            targetCurl = curlWithMbedtls p cFlags;
            targetGhosttyVt = ghosttyVtWithFlags p {
              inherit zigCpu zigTarget;
              optimize = "ReleaseFast";
            };
            curlSoname = if p.stdenv.hostPlatform.isDarwin then "libcurl.4.dylib" else "libcurl.so.4";
            rustTargetEnv = lib.toUpper (
              builtins.replaceStrings [ "-" ] [ "_" ] p.stdenv.hostPlatform.rust.rustcTarget
            );

            mkStage =
              {
                stagePname,
                stageLua,
                stageRustFlags,
                stageDoCheck,
                stagePassthru ? (_: { }),
              }:
              p.rustPlatform.buildRustPackage (finalAttrs: {
                pname = stagePname;
                version = "0.4.0";
                src = lib.cleanSource ./.;

                cargoLock.lockFile = ./Cargo.lock;

                nativeBuildInputs = [
                  p.buildPackages.pkg-config
                  p.buildPackages.lua5_5
                ];

                buildInputs = [
                  stageLua
                  targetZlib
                  targetZlib.static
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

                doCheck = stageDoCheck;
                stripAllList = [ "bin" ];

                env = {
                  PSI_CA_BUNDLE_FILE = "${p.cacert}/etc/ssl/certs/ca-bundle.crt";
                  PSI_LIBCURL_PATH = "${lib.getLib targetCurl}/lib/${curlSoname}";
                  PSI_LUA_BOOT_FILE = "";
                  PSI_GIT_COMMIT = self.shortRev or self.dirtyShortRev or "unknown";
                  PSI_BUILD_LUA = "${p.buildPackages.lua5_5}/bin/lua";
                  PSI_BUILD_LUAC = "${p.buildPackages.lua5_5}/bin/luac";
                  PSI_LUA_STATIC = if staticLua then "1" else "0";
                  PSI_ZLIB_STATIC = "1";
                  LIBGHOSTTY_VT_STATIC = if staticGhosttyVt then "1" else "0";
                }
                // lib.optionalAttrs (stageRustFlags != "") {
                  "CARGO_TARGET_${rustTargetEnv}_RUSTFLAGS" = stageRustFlags;
                };

                postInstall = ''
                  install -Dm644 lua/boot.lua "$out/share/psi/boot.lua"
                  (
                    cd lua
                    find psi -type f -name '*.lua' -exec install -Dm644 {} "$out/share/psi/{}" \;
                  )
                  install -Dm644 psi.1 "$out/share/man/man1/psi.1"
                '';

                passthru = stagePassthru finalAttrs;

                meta = psiMeta // extraMeta;
              });

            pgoStage1 = mkStage {
              stagePname = "${pname}-pgo-stage1";
              stageLua = luaWithLlvmPgo p cFlags "-fprofile-generate" "-fprofile-generate";
              stageRustFlags = lib.concatStringsSep " " (
                lib.filter (s: s != "") [
                  rustFlags
                  "-Cprofile-generate=/tmp/psi-pgo"
                ]
              );
              stageDoCheck = false;
            };

            pgoProfile = p.runCommand "${pname}-pgo-profile" { } ''
              set -euo pipefail
              tmp="$(mktemp -d)"
              profdir="$tmp/prof"
              mkdir -p "$profdir" "$tmp/home" "$tmp/cfg" "$tmp/state" "$tmp/cache" "$tmp/work"
              export HOME="$tmp/home"
              export XDG_CONFIG_HOME="$tmp/cfg"
              export XDG_STATE_HOME="$tmp/state"
              export XDG_CACHE_HOME="$tmp/cache"
              export PGO_TMP="$tmp/work"
              export LLVM_PROFILE_FILE="$profdir/psi-%p-%m.profraw"

              for _ in 1 2 3 4 5; do
                "${pgoStage1}/bin/psi" --version > /dev/null
                "${pgoStage1}/bin/psi" --no-extensions --no-trust --eval 'return 1' > /dev/null
              done

              cat > "$tmp/train.lua" <<'EOF'
              ${pgoTrainScript}
              EOF
              "${pgoStage1}/bin/psi" --no-extensions --no-trust --eval "dofile('$tmp/train.lua')" > /dev/null

              mkdir -p "$out"
              "${p.rustc.llvmPackages.llvm}/bin/llvm-profdata" merge -o "$out/merged.profdata" "$profdir"/*.profraw
              test -s "$out/merged.profdata"
            '';

            finalLua =
              if usePgo then
                luaWithLlvmPgo p cFlags
                  "-fprofile-use=${pgoProfile}/merged.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date"
                  ""
              else
                luaWithFlags p cFlags;

            finalRustFlags =
              if usePgo then
                lib.concatStringsSep " " (
                  lib.filter (s: s != "") [
                    rustFlags
                    "-Cprofile-use=${pgoProfile}/merged.profdata"
                    "-Cllvm-args=-pgo-warn-missing-function=false"
                  ]
                )
              else
                rustFlags;

            mkPassthru =
              finalAttrs:
              {
                tests = lib.optionalAttrs canExecute (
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
              }
              // lib.optionalAttrs usePgo {
                inherit pgoProfile pgoStage1;
              };

            unwrapped = mkStage {
              stagePname = pname;
              stageLua = finalLua;
              stageRustFlags = finalRustFlags;
              stageDoCheck = canExecute;
              stagePassthru = mkPassthru;
            };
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
          psi-pgo = mkPsi {
            pname = "psi-pgo";
            enablePgo = true;
          };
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
            enablePgo = system == "aarch64-linux";
            cFlags = "-O3 -mcpu=cortex-a53+crc+nocrypto -mtune=cortex-a53";
            rustFlags = "-C target-cpu=cortex-a53 -C target-feature=+crc,-crypto,-aes,-sha2";
            zigCpu = "cortex_a53+crc-crypto";
            zigTarget = "aarch64-linux-gnu";
            extraMeta.description = "psi coding agent tuned for UZ801 (ARM Cortex-A53 r0p0 +crc -crypto, PGO on native aarch64)";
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
            zlibPkg.static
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
            PSI_LIBCURL_PATH = "${lib.getLib curlPkg}/lib/${
              if pkgs.stdenv.hostPlatform.isDarwin then "libcurl.4.dylib" else "libcurl.so.4"
            }";
            PSI_BUILD_LUA = "${luaPkg}/bin/lua";
            PSI_BUILD_LUAC = "${luaPkg}/bin/luac";
            PSI_LUA_STATIC = "1";
            PSI_ZLIB_STATIC = "1";
            LIBGHOSTTY_VT_STATIC = "1";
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
