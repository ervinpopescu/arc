{
  description = "Reproducible tooling, devShell, and offline checks for ARC";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
      pkgsFor = system: nixpkgs.legacyPackages.${system};
      pythonEnv = pkgs: pkgs.python3.withPackages (ps: [ ps.pyyaml ]);
    in
    {
      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.bash
              pkgs.curl
              pkgs.gettext # envsubst
              pkgs.git
              pkgs.gnumake
              pkgs.hadolint
              pkgs.jq
              pkgs.kubectl
              pkgs.kubernetes-helm
              pkgs.minikube
              pkgs.pre-commit
              pkgs.shellcheck
              (pythonEnv pkgs)
            ];
          };
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          py = pythonEnv pkgs;
          src = self;
        in
        {
          shellcheck = pkgs.runCommand "arc-shellcheck" {
            nativeBuildInputs = [
              pkgs.findutils
              pkgs.shellcheck
            ];
          } ''
            cd ${src}
            find scripts tests runners -name '*.sh' -print0 | sort -z | xargs -0 -r shellcheck
            touch $out
          '';

          hadolint = pkgs.runCommand "arc-hadolint" {
            nativeBuildInputs = [ pkgs.hadolint ];
          } ''
            hadolint --failure-threshold error \
              ${src}/images/base/Dockerfile \
              ${src}/images/qtile/Dockerfile
            touch $out
          '';

          python-tests = pkgs.runCommand "arc-python-tests" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              py
            ];
          } ''
            cp -r ${src} repo
            chmod -R u+w repo
            cd repo
            patchShebangs scripts tests
            # Rewrite shebangs and hardcoded /bin tool paths in test mocks.
            substituteInPlace tests/minikube/test_label_runner_nodes.py \
              --replace-fail '#!/bin/sh' '#!${pkgs.bash}/bin/bash'
            substituteInPlace tests/minikube/test_heal_nodes.py \
              --replace-fail '#!/bin/bash' '#!${pkgs.bash}/bin/bash' \
              --replace-fail '/bin/sleep' '${pkgs.coreutils}/bin/sleep'
            python3 -m unittest \
              tests/minikube/test_label_runner_nodes.py \
              tests/minikube/test_heal_nodes.py
            touch $out
          '';

          yaml-check = pkgs.runCommand "arc-yaml-check" {
            nativeBuildInputs = [ py ];
          } ''
            python3 - ${src} <<'PY'
            import pathlib
            import sys
            import yaml

            root = pathlib.Path(sys.argv[1])
            files = sorted(list(root.rglob("*.yaml")) + list(root.rglob("*.yml")))
            for path in files:
                list(yaml.safe_load_all(path.read_text(encoding="utf-8")))
            print(f"Validated {len(files)} YAML files.")
            PY
            touch $out
          '';

          shell-tests = pkgs.runCommand "arc-shell-tests" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.diffutils
              pkgs.gawk
              pkgs.gnumake
              pkgs.gnugrep
              pkgs.gnused
              pkgs.jq
              py
            ];
          } ''
            cp -r ${src} repo
            chmod -R u+w repo
            cd repo
            patchShebangs scripts tests
            substituteInPlace Makefile \
              --replace-fail 'SHELL := /bin/bash' 'SHELL := ${pkgs.bash}/bin/bash'
            # Rewrite shebangs inside dynamically generated test mocks.
            substituteInPlace \
              tests/manifests/lint_test.sh \
              tests/audit/test_findings.sh \
              tests/audit/test_maintenance_units.sh \
              tests/cluster/test_cluster_scripts.sh \
              tests/images/test_images_missing.sh \
              tests/workflows/test_cleanup_images.sh \
              --replace-quiet '#!/usr/bin/env bash' '#!${pkgs.bash}/bin/bash' \
              --replace-quiet '#!/bin/bash' '#!${pkgs.bash}/bin/bash' \
              --replace-quiet '#!/bin/sh' '#!${pkgs.bash}/bin/bash'
            export HOME="$(mktemp -d)"
            bash tests/manifests/lint_test.sh
            bash tests/audit/test_findings.sh
            bash tests/cluster/test_cluster_scripts.sh
            bash tests/audit/test_maintenance_units.sh
            bash tests/images/test_images_missing.sh
            bash tests/workflows/test_cleanup_images.sh
            touch $out
          '';
        }
        // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          # Linux-only: test_cleanup_nodes.py reads /proc/self/mountinfo and invokes ionice.
          python-cleanup-tests = pkgs.runCommand "arc-python-cleanup-tests" {
            nativeBuildInputs = [
              pkgs.bash
              pkgs.coreutils
              pkgs.findutils
              pkgs.util-linux
              py
            ];
          } ''
            cp -r ${src} repo
            chmod -R u+w repo
            cd repo
            patchShebangs scripts tests
            substituteInPlace tests/minikube/test_cleanup_nodes.py \
              --replace-fail '#!/bin/bash' '#!${pkgs.bash}/bin/bash' \
              --replace-fail '/bin/sleep' '${pkgs.coreutils}/bin/sleep' \
              --replace-fail '/usr/bin/stat' '${pkgs.coreutils}/bin/stat' \
              --replace-fail '/usr/bin/test' '${pkgs.coreutils}/bin/test' \
              --replace-fail '/usr/bin/{n}' '${pkgs.coreutils}/bin/{n}'
            python3 -m unittest tests/minikube/test_cleanup_nodes.py
            touch $out
          '';
        }
      );
    };
}
