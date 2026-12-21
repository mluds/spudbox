{
  rustPlatform,
  lib,
  ffmpeg-full,
}:
rustPlatform.buildRustPackage {
  pname = "media-fixup";
  version = "0.1.0";
  src = lib.cleanSourceWith {
    src = ./.;
    filter = path: _: baseNameOf path != "target";
  };
  cargoLock.lockFile = ./Cargo.lock;
  nativeCheckInputs = [ ffmpeg-full ];
  meta.mainProgram = "media-fixup";
}
