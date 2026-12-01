#!/usr/bin/env bash
# install_crane.sh — crane (go-containerregistry) in der gepinnten Version, per SHA-256 geprueft, nach <ordner>/crane. Eine Adresse
# fuer den Pin: Spiegel der Docker-Hub-Abbilder (scripts/ci_images.ps1), Register ohne Docker in genericity und tests/install/debian_vm.sh.
# crane kopiert Manifeste byte-genau. skopeo 1.20 will die OCI-Indizes von n8n und tailscale umschreiben und scheitert dann an
# --preserve-digests (1.13.3 kopiert sie; nachgestellt gegen ein lokales registry:2).
# Das Archiv bleibt in <ordner> liegen: liegt es dort schon mit passender Pruefsumme (Zwischenspeicher), wird nicht geladen.
# Aufruf: bash scripts/ci/install_crane.sh <ordner>     Exit: 0 = installiert; 1 = Download oder Pruefsumme falsch.
set -euo pipefail
CRANE_VERSION=v0.22.1
CRANE_SHA256=0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0
dir="${1:?Aufruf: install_crane.sh <ordner>}"
mkdir -p "$dir"
if ! echo "${CRANE_SHA256}  $dir/crane.tgz" | sha256sum -c - >/dev/null 2>&1; then
  curl -fsSL --retry 5 --retry-all-errors "https://github.com/google/go-containerregistry/releases/download/${CRANE_VERSION}/go-containerregistry_Linux_x86_64.tar.gz" -o "$dir/crane.tgz"
  echo "${CRANE_SHA256}  $dir/crane.tgz" | sha256sum -c - >/dev/null
fi
tar -xzf "$dir/crane.tgz" -C "$dir" crane
"$dir/crane" version >/dev/null
