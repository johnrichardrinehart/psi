{
  lib,
  stdenv,
  cmake,
  ninja,
  goose-src,
}:

stdenv.mkDerivation {
  pname = "goose";
  version = "0-unstable-${goose-src.shortRev or "dev"}";
  src = goose-src;

  patches = [ ./goose-psi-perf.patch ];

  nativeBuildInputs = [
    cmake
    ninja
  ];

  cmakeFlags = [
    "-DGOOSE_VERSION=${goose-src.shortRev or "dev"}"
    "-DGOOSE_TCC_LIB_PATH=${placeholder "out"}/share/goose/tcclib"
    "-DGOOSE_STDLIB_PATH=${placeholder "out"}/share/goose/stdlib"
  ];

  # CMakeLists.txt does not define install() targets.
  installPhase = ''
    runHook preInstall
    install -Dm755 goose "$out/bin/goose"
    mkdir -p "$out/share/goose"
    cp -r tcclib "$out/share/goose/tcclib"
    cp -r ../stdlib "$out/share/goose/stdlib"
    runHook postInstall
  '';

  meta = {
    description = "The Goose programming language compiler";
    homepage = "https://github.com/aardappel/goose";
    license = lib.licenses.asl20;
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
      "x86_64-darwin"
      "aarch64-darwin"
    ];
    mainProgram = "goose";
  };
}
