#!/usr/bin/env bash
set -euo pipefail

echo "[init-pgbackrest] Ensuring pgBackRest stanza 'main' is initialized..."
if pgbackrest --stanza=main stanza-create; then
    echo "[init-pgbackrest] Stanza 'main' created successfully."
else
    echo "[init-pgbackrest] Warning: stanza-create deferred until primary is listening on TCP."
fi
