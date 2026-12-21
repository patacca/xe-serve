{
  description = "xe-serve development and packaging for Intel Arc";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;
      # Patch releases may reuse a previous kernel pack.
      lines = lib.splitString "\n" (builtins.readFile ./install.sh);
      setting = key: lib.removeSuffix "\"" (lib.removePrefix "${key}=\""
        (lib.findSingle (lib.hasPrefix "${key}=\"") (throw "Missing ${key}") (throw "Duplicate ${key}") lines));
      version = lib.removePrefix "v" (setting "XE_SERVE_VERSION");
      pack = setting "KERNEL_PACK_VERSION";
      archive = pkgs.fetchurl {
        url = "https://github.com/SergiioB/xe-serve/releases/download/${pack}/xe-serve-kernels-${pack}.tar.gz";
        sha256 = setting "KERNELS_SHA256";
      };
      driver = pkgs.intel-compute-runtime;
      # The loader discovers drivers dynamically; link-time dependencies alone are insufficient.
      runtimePath = lib.makeLibraryPath [ pkgs.level-zero pkgs.stdenv.cc.cc driver pkgs.libwebp ];
      kernelTools = [ driver pkgs.python3 ];
      kernels = local: pkgs.runCommand "xe-serve-kernels-${if local then "local" else pack}" {
        nativeBuildInputs = lib.optionals local kernelTools;
      } ''
        mkdir -p "$out"
        ${if local then ''
          cp ${./kernels}/{*.cl,*.h,build_all.sh} .
          BUILD_ALL_JOBS="$NIX_BUILD_CORES" bash build_all.sh
          cp *.bin *.spv "$out/"
        '' else ''
          tar xzf ${archive} -C "$out"
        ''}
        for stem in ${setting "KERNEL_STEMS"}; do
          for suffix in .spv _bmg_g21.bin _bmg_g31.bin; do
            test -s "$out/$stem$suffix" || { echo "Missing $stem$suffix" >&2; exit 1; }
          done
        done
      '';
      engine = pkgs.stdenv.mkDerivation {
        pname = "xe-serve";
        inherit version;
        src = lib.fileset.toSource {
          root = ./.;
          fileset = lib.fileset.unions [ ./CMakeLists.txt ./src ./third_party ./LICENSE ./NOTICE ];
        };
        nativeBuildInputs = [ pkgs.cmake pkgs.ninja pkgs.lld pkgs.makeBinaryWrapper ];
        buildInputs = [ pkgs.level-zero ];
        cmakeBuildType = "Release";
        buildFlags = [ "xe-serve" ];
        installPhase = ''
          install -Dm755 xe-serve "$out/bin/xe-serve"
          install -Dm644 -t "$out/share/doc/xe-serve" ../LICENSE ../NOTICE
          wrapProgram "$out/bin/xe-serve" --prefix LD_LIBRARY_PATH : ${runtimePath} \
            --prefix PATH : ${lib.makeBinPath [ pkgs.curl ]}
          ln -s ${kernels false} "$out/kernels"
        '';
        meta.mainProgram = "xe-serve";
      };
    in {
      packages.${system} = {
        default = engine;
        kernels = kernels false;
        kernels-local = kernels true;
        docker = pkgs.dockerTools.buildLayeredImage {
          name = "xe-serve";
          tag = "v${version}";
          contents = [ pkgs.cacert pkgs.dockerTools.binSh ];
          extraCommands = ''
            mkdir -p opt/xe-serve usr/local/bin tmp
            chmod 1777 tmp
            ln -s ${engine}/bin/xe-serve usr/local/bin/xe-serve
            ln -s ${engine}/bin opt/xe-serve/build
            ln -s ${engine}/kernels opt/xe-serve/kernels
            ln -s ${engine}/share/doc/xe-serve/{LICENSE,NOTICE} opt/xe-serve/
          '';
          config = {
            WorkingDir = "/opt/xe-serve";
            Entrypoint = [ "/usr/local/bin/xe-serve" ];
            Cmd = [ "serve" "--host" "0.0.0.0" "--port" "8000" ];
            ExposedPorts."8000/tcp" = { };
            Env = [ "SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt" ];
            Labels = {
              "org.opencontainers.image.version" = "v${version}";
              "org.opencontainers.image.licenses" = "Apache-2.0";
            };
          };
        };
      };
      devShells.${system}.default = pkgs.mkShell {
        inputsFrom = [ engine ];
        packages = kernelTools ++ [ pkgs.ccache pkgs.curl pkgs.git ];
        shellHook = ''
          export LD_LIBRARY_PATH=${runtimePath}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
        '';
      };
      checks.${system}.release = pkgs.runCommand "xe-serve-release-check" { } ''
        ${engine}/bin/xe-serve --version > "$out"
        grep -F 'xe-serve ${version} ' "$out"
        grep -F 'kernel-pack ${pack}/sha256 ${builtins.substring 0 8 (setting "KERNELS_SHA256")}' "$out"
      '';
    };
}
