# /etc/n8n/n8n.env — rendered by provisioning (chmod 640 root:n8n). DO NOT hand-edit
# secrets: the provisioning core generates them ONCE and preserves them on re-run.
# Syntax: plain KEY=value, no quoting, no shell expansion (the n8n container's entrypoint reads each line raw, compose.yml).
#
# This file is re-rendered from this template on EVERY run: hand edits are lost. Put your own overrides into
# /etc/lifeagents/core.env instead (the n8n container reads it after this file, so its entries win).

# --- secret (generated once; changing it makes ALL stored credentials undecryptable) ---
N8N_ENCRYPTION_KEY=@@N8N_ENCRYPTION_KEY@@

# --- database (PostgreSQL container in the same network namespace) ---
DB_TYPE=postgresdb
DB_POSTGRESDB_HOST=127.0.0.1
DB_POSTGRESDB_PORT=5432
DB_POSTGRESDB_DATABASE=@@N8N_DB_NAME@@
DB_POSTGRESDB_USER=@@N8N_DB_USER@@
DB_POSTGRESDB_PASSWORD=@@N8N_DB_PASSWORD@@

# --- listener (the edge Caddy is the public face) ---
# 0.0.0.0 inside the anchor's network namespace: reachable only over the internal network to the edge (compose.yml);
# only the edge publishes ports.
N8N_LISTEN_ADDRESS=@@N8N_LISTEN_ADDRESS@@
N8N_PORT=@@N8N_PORT@@
# The reverse proxy must forward ONLY /webhook* — the n8n UI/REST is never served over public HTTPS,
# only over localhost/LAN http (UI access + the internal owner-setup/API-key mint). A Secure-flagged
# auth cookie is NOT sent by clients over http -> every login (incl. the headless mint) would 401.
# So the cookie must be non-Secure for this architecture.
N8N_SECURE_COOKIE=false
N8N_PROTOCOL=@@N8N_PROTOCOL@@
N8N_HOST=@@N8N_HOST@@
N8N_USER_FOLDER=@@N8N_USER_FOLDER@@

# --- external URLs (set once a domain exists; WEBHOOK_URL drives Telegram webhook paths) ---
N8N_EDITOR_BASE_URL=@@N8N_EDITOR_BASE_URL@@
WEBHOOK_URL=@@WEBHOOK_URL@@
# Two X-Forwarded hops in the Docker stack: Tailscale Funnel or the wan Caddy, then the edge Caddy (lib/install_n8n.sh).
N8N_PROXY_HOPS=@@N8N_PROXY_HOPS@@

# --- operational ---
GENERIC_TIMEZONE=@@TIMEZONE@@
N8N_DIAGNOSTICS_ENABLED=false
N8N_RUNNERS_ENABLED=true
# Max seconds per Code-node task. 300 is the n8n 2.x default; n8n 3 lowers it to 60. Pinned so an n8n upgrade cannot
# shorten it silently (and the unset-variable deprecation notice at start goes away).
N8N_RUNNERS_TASK_TIMEOUT=300
# Code/expression nodes must never read the process environment (it carries the host secrets from core.env).
# This is the n8n 2.x default; pinned so a changed default can never open it silently.
N8N_BLOCK_ENV_ACCESS_IN_NODE=true
