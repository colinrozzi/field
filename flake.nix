{
  description = "field: the node and its peer as packages a host installs (0307; package/, docs/SPEC-node.md)";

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
        url = "https://github.com/colinrozzi/wisp/releases/download/v0.1.88/theater-repl-linux-x86_64";
        sha256 = "75ccf2b03651cdf140f00e7f88998fd2ddf19b564e4fd641936c6184644e1612";
      };
      # NAME.wasm: its start file and the modules it loads (as field/<file>.wisp inside the package),
      # bundled against package/NAME.toml. compile: modules compiled to packages and composed in
      # (compiled Wisp; wisp docs/changes/WISP-COMPILER.md), each "file=host interfaces it may
      # import"; a module it embeds and other files require (paths) is shared, one copy
      bundle = name: files: compile: pkgs.runCommand "${name}-wasm" { nativeBuildInputs = [ pkgs.binaryen ]; } ''
        export HOME=$TMPDIR
        cp ${bundler} $TMPDIR/theater-repl; chmod +x $TMPDIR/theater-repl
        mkdir -p src/field $out
        ${lib.concatMapStrings (f: "cp ${./. + "/${f}.wisp"} src/field/${f}.wisp\n") files}
        $TMPDIR/theater-repl bundle --manifest ${./package + "/${name}.toml"} \
          ${lib.concatMapStrings (c: "--compile field/${c} ") compile}$TMPDIR/${name} src \
          ${lib.concatMapStringsSep " " (f: "field/${f}.wisp") files}
        cp $TMPDIR/${name}.wasm $out/${name}.wasm
      '';
      # the node's store compiled (0331: admit 59.9 -> 31.4 ms, pull 322 -> 104 ms; eventmodel and
      # idmodel are compiled in with it, paths is shared), with the host interfaces it calls
      node = bundle "field-node" [ "node" "server" "store" "subscribe" "door" "forwarder" "paths" "idmodel" "eventmodel" ]
        [ "store.wisp=theater:simple/filesystem,theater:simple/keys,theater:simple/message-server-host,theater:simple/timer" ];
      peer = bundle "field-peer" [ "peer-package" "peer" "paths" ] [ ];
      gate = bundle "field-gate" [ "gate-package" "gate" "paths" ] [ ];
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
