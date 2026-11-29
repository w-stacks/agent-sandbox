#!/usr/bin/env bash
set -euo pipefail

ORCA_PORT="${ORCA_PORT:-6768}"
ARGS=(serve --bind 0.0.0.0 --port "${ORCA_PORT}")

if [ -n "${ORCA_PAIRING_ADDRESS:-}" ]; then
    ARGS+=(--pairing-address "${ORCA_PAIRING_ADDRESS}")
fi
if [ "${ORCA_MOBILE_PAIRING:-false}" = "true" ]; then
    ARGS+=(--mobile-pairing)
fi

exec /usr/local/bin/entrypoint.sh orca-ide "${ARGS[@]}" "$@"