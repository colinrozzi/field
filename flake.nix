{
  description = "field: the node and its peer as packages a host installs (0307; package/, SPEC-node.md)";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };
      lib = pkgs.lib;
      # the bundler: theater-repl's own linux release binary (statically linked), the version
      # tests.yml pins, by the release's published sha256. `bundle --manifest` writes a package that
      # imports exactly what its manifest's handlers grant, with this binary's interpreter in it;
      # binaryen's wasm-merge composes the crypto library
      bundler = pkgs.fetchurl {
        url = "https://github.com/colinrozzi/wisp/releases/download/v0.1.66/theater-repl-linux-x86_64";
        sha256 = "6400533b6fa76a26a5568c4154deb359d769cc2a7e1da11ab13035119154ff0b";
      };
      # NAME.wasm: its start file and the modules it loads (as field/<file>.wisp inside the package),
      # bundled against package/NAME.toml
      bundle = name: files: pkgs.runCommand "${name}-wasm" { nativeBuildInputs = [ pkgs.binaryen ]; } ''
        export HOME=$TMPDIR
        cp ${bundler} $TMPDIR/theater-repl; chmod +x $TMPDIR/theater-repl
        mkdir -p src/field $out
        ${lib.concatMapStrings (f: "cp ${./. + "/${f}.wisp"} src/field/${f}.wisp\n") files}
        $TMPDIR/theater-repl bundle --manifest ${./package + "/${name}.toml"} $TMPDIR/${name} src \
          ${lib.concatMapStringsSep " " (f: "field/${f}.wisp") files}
        cp $TMPDIR/${name}.wasm $out/${name}.wasm
      '';
      node = bundle "field-node" [ "node" "server" "store" "subscribe" "door" "forwarder" "paths" "idmodel" "eventmodel" ];
      peer = bundle "field-peer" [ "peer-package" "peer" "paths" ];
      gate = bundle "field-gate" [ "gate-package" "gate" "paths" ];
      # what a host installs, and what a release publishes: both packages, their sha256s, and the
      # manifest templates they were bundled against
      packages = pkgs.runCommand "field-packages" { } ''
        mkdir -p $out
        cp ${node}/field-node.wasm ${peer}/field-peer.wasm ${gate}/field-gate.wasm $out/
        cp ${./package/field-node.toml} $out/field-node.toml
        cp ${./package/field-peer.toml} $out/field-peer.toml
        cp ${./package/field-gate.toml} $out/field-gate.toml
        (cd $out && for p in field-node field-peer field-gate; do sha256sum $p.wasm > $p.wasm.sha256; done)
      '';
    in
    {
      packages.${system} = {
        inherit packages;
        default = packages;
        field-node = node;
        field-peer = peer;
        field-gate = gate;
      };
    };
}
