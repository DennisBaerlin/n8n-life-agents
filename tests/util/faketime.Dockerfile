# Test-DB mit verstellbarer Server-Uhr (db_test.ps1 -Date): postgres plus libfaketime. Lokal baut bootstrap_test_db.ps1 das
# Abbild, auf GitHub baut es einmal mirror-images.yml (scripts/ci_images.ps1 -Mirror) und die Jobs ziehen es aus dem Spiegel.
# BASE setzt der Aufrufer auf den postgres-Pin aus provisioning/compose/compose.yml (Get-DbTestFaketimeImage).
ARG BASE=postgres:17
FROM ${BASE}
# Nur der Starter /usr/local/bin/postgres (im PATH vor dem echten Binary) laedt die Bibliothek: sie trifft damit allein den
# laufenden Server. initdb samt dessen Zwischen-Server (pg_ctl ruft das Binary mit vollem Pfad) und das bash-Startskript des
# Abbilds, das mit vorgeladener libfaketime haengen kann, bleiben auf echter Uhr.
RUN set -eux; \
    apt-get -o Acquire::Retries=5 update; \
    apt-get -o Acquire::Retries=5 install -y --no-install-recommends libfaketime; \
    rm -rf /var/lib/apt/lists/*; \
    lib="$(dpkg -L libfaketime | grep '/libfaketime\.so\.1$')"; \
    test -f "$lib"; \
    printf '#!/bin/sh\nexec env LD_PRELOAD=%s %s "$@"\n' "$lib" "/usr/lib/postgresql/$PG_MAJOR/bin/postgres" > /usr/local/bin/postgres; \
    chmod 0755 /usr/local/bin/postgres
