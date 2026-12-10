# master.Dockerfile — das eine eigene Image des Docker-Verbunds: darin laeuft provision.sh (LIFEAGENTS_RUNTIME=compose,
# compose.yml). Kein Datenbank-, n8n- oder Gateway-Server, nur die Werkzeuge des Installers + Docker-CLI mit Compose-Plugin,
# um die anderen Container des Verbunds zu steuern (lib/runtime.sh, Positivliste).
#
# Bau-Kontext = der Release-Baum, genau wie das Release-Asset (`git archive`, nur getrackte Dateien, LF laut .gitattributes):
#   git archive --format=tar HEAD provisioning packages .gitattributes | docker build -f provisioning/compose/master.Dockerfile -t <name> -
# Bau fuer amd64 + arm64 und Veroeffentlichung: scripts/build_master_image.ps1; den Digest traegt scripts/lib/release_images.ps1 in compose.yml ein.
FROM node:24-bookworm-slim@sha256:115c0283a4266dd3efe6c0cd3841738842d8fd66fb8b4fd2eebbaee2ff7d27b8 AS node
FROM docker:cli@sha256:4e60c31615e83523afbb59773b25d055c0da9edcd5f80a4c6a6eebad49de1a25 AS dockercli
FROM debian:12-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
# zlib1g steht ausdruecklich dabei: apt hebt eine Bibliothek des Grundbilds sonst nicht auf den Stand von bookworm-security.
RUN apt-get update \
 && apt-get install -y --no-install-recommends bash jq curl gnupg ca-certificates openssl util-linux procps iproute2 zlib1g \
 && rm -rf /var/lib/apt/lists/*
# Node (glibc-Build, Hauptversion 24 = NODE_MAJOR-Pin) fuer die n8n-Korrektur, die DNS-Probe und den Wizard (wizard/server.js); Docker-CLI ist statisch.
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=dockercli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=dockercli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose
# uid/gid 1000 = Nutzer "node" in den n8n-/Gateway-Images: Dateien root:n8n 0640 in den geteilten Volumes bleiben dort lesbar.
RUN groupadd -g 1000 n8n && useradd -u 1000 -g 1000 -M -d /nonexistent -s /usr/sbin/nologin n8n
COPY provisioning /opt/lifeagents/provisioning
COPY packages /opt/lifeagents/packages
# Die CLI selbst legt install_cli ins Volume rt_tree (ueberlebt jede Neuanlage des master, Update = Image-Wechsel); bis zur
# ersten Installation zeigt der Link ins Leere (die Tick-Schleife in compose.yml wartet so still).
RUN ln -s /usr/local/lib/lifeagents/bin/lifeagents /usr/local/bin/lifeagents
# Kern (`docker run … <master> stack <verb>`, compose/stack.sh): geht vor der ersten Installation, die CLI oben noch nicht.
RUN printf '#!/bin/sh\nexec bash /opt/lifeagents/provisioning/compose/stack.sh "$@"\n' > /usr/local/bin/stack \
 && chmod 0755 /usr/local/bin/stack
# io.lifeagents.core = Fassung des Kern-Vertrags ("v" der JSON-Zeilen). Ein Kern gibt nur an Abbilder mit diesem Etikett
# weiter (lib/stack_core.sh sc_delegate); Abbilder ohne kennen `stack` nicht.
LABEL io.lifeagents.core="1"
# Release-Tag dieses Images (build_master_image.ps1 -Version). provision.sh schreibt ihn in VERSION; ein Lauf ohne Nummer liest
# ihn ueber docker inspect nach (common.sh release_tag_resolve). Ohne -Version gebaut (dev) bricht ein Release-Lauf darum ab:
# lokale Baue mit --build-arg RELEASE_TAG=dev-<rev>. Explizite Setzer (update_runner, upgrade_guard-Rueckweg) gehen vor.
ARG RELEASE_TAG=dev
ENV RELEASE_TAG=$RELEASE_TAG
ENV LANG=C.UTF-8 LC_ALL=C.UTF-8 LIFEAGENTS_RUNTIME=compose
WORKDIR /opt/lifeagents
# Ruhe-Prozess eines master ohne Verbund (`docker run <master>`); im Verbund ersetzt compose.yml ihn durch Wizard und Tick-Schleife.
CMD ["sleep", "infinity"]
