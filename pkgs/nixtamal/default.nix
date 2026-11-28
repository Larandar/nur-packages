# Upstream's darcs `next`, with runner tools: `nixtamal.override {packages = [nushell];}`.
{
  lib,
  mkShell,
  ocamlPackages,
  python3Packages,
  testers,
  nixtamal,
  src,
  # Tools put first on the runner's PATH, for `fresh-cmd` pipelines; the caller's PATH follows.
  packages ? [],
}: let
  wrapper = ''wrapProgram "$bin/bin/nixtamal" --prefix PATH : '';

  package = nixtamal.overrideAttrs (finalAttrs: prev:
    {
      # Forced only when the derivation is used, so `.override` on the default stays quiet.
      version = let
        darcs = builtins.elemAt (lib.importJSON ../../nix/tamal/lock.json).i.nixtamal.kd 1;
      in "2.3.0-unstable-${builtins.substring 0 10 darcs.dt}";

      inherit src;

      passthru =
        prev.passthru
        // {
          tests.version = testers.testVersion {
            package = finalAttrs.finalPackage.bin;
            command = "nixtamal --version";
          };

          # Enough for `dune build`; `lib/dune` preprocesses with ppx_deriving_qcheck, and `doc/dune` runs rst2man.
          devShell = mkShell {
            nativeBuildInputs = [
              ocamlPackages.ocaml
              ocamlPackages.dune_3
              ocamlPackages.findlib
              ocamlPackages.ppx_deriving
              ocamlPackages.ppx_deriving_qcheck
              python3Packages.docutils
              python3Packages.pygments
            ];
            buildInputs = prev.buildInputs ++ prev.propagatedBuildInputs;
          };
        };
    }
    // lib.optionalAttrs (packages != []) {
      installPhase = assert lib.hasInfix wrapper prev.installPhase;
        builtins.replaceStrings [wrapper] ["${wrapper}${lib.makeBinPath packages}:"] prev.installPhase;
    });
in
  package
