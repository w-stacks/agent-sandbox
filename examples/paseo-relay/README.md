# Standalone Public Paseo Relay (DMZ Template)

Deploys `paseo-relay` as an isolated public-facing DMZ service behind `caddy-docker-proxy`, attached **only** to the external `caddy_ext` network (never `agent_net`, `moli_net`, or `paseo_relay_net`).

## Security Notes

- **Unauthenticated E2EE relay:** `getpaseo/paseo-relay` forwards end-to-end encrypted Paseo frames and does **not** authenticate callers. Anyone who knows your relay domain can route traffic through it; rely on the container CPU/memory limits, `PASEO_RELAY_ACCEPTORS` / `PASEO_RELAY_CONNECTIONS_PER_ACCEPTOR`, `PASEO_RELAY_INGRESS_BUDGET_BYTES`, and Paseo Relay's built-in OOM guard to bound resource usage.
- **Caddy route & header hygiene:**
  - `0_handle` blocks `/metrics` (`HTTP 403`) so BEAM/session telemetry is not exposed publicly.
  - `1_handle` proxies `/ws`, `/health`, `/ready`, etc., and strips client-supplied `x-paseo-rerouted` and `x-reroute-target` headers to prevent route-spoofing.
  - `Origin` headers are **not** blocked because Paseo browser clients legitimately send `Origin` when connecting to the relay (payloads are E2EE and there is no cookie-based session auth).
- **Single-node non-distributed runtime hardening:** Uses the upstream official `ghcr.io/getpaseo/paseo-relay:latest` image (currently `linux/amd64` only, based on `debian:bookworm-slim`) and hardens it in Compose with `user: "10001:10001"`, `read_only: true`, `/tmp` `tmpfs`, `HOME=/tmp`, `RELEASE_TMP=/tmp`, `ERL_CRASH_DUMP=/dev/null`, `cap_drop: [ALL]`, `no-new-privileges:true`, and `RELEASE_DISTRIBUTION=none` (disabling `epmd` on port `4369`).
  - For production deployments, pin `PASEO_RELAY_IMAGE` to an immutable `@sha256:<digest>` or `:sha-<commit>`.
  - The official image ships a world-readable `/app/releases/COOKIE` (unused while `RELEASE_DISTRIBUTION=none`); if you ever enable multi-node clustering (`RELEASE_DISTRIBUTION=name|sname`), you **must** set a high-entropy `RELEASE_COOKIE`.
  - On ARM64 hosts running under QEMU/Rosetta emulation, set `ERL_FLAGS="+JMsingle true"` to avoid OTP 29 JIT dual-mapping segfaults.

## Quick Start

```bash
cp .env.example .env
# Edit .env: set PASEO_RELAY_IMAGE and PASEO_RELAY_PUBLIC_SITE (e.g. relay.example.com)
docker compose up -d
```

Point `paseo-server` in your main `agent-sandbox` `.env` to this relay:

```dotenv
PASEO_RELAY_ENABLED=true
PASEO_RELAY_ENDPOINT=relay.example.com:443
PASEO_RELAY_USE_TLS=true
```
