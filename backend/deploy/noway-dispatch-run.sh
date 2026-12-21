#!/bin/sh
# Noway dispatcher runner. Starts one bounded worker per reserved job.
#
# The dispatcher (app.dispatcher) owns reservation, retry/backoff, capability
# gating and lease recovery. This wrapper only execs it with the worker command
# template; {job_id}, {format} and {pipeline} are filled per reserved job.
#
# Stages (each must be ready before the next):
#  1. NOWAY_DISPATCH_COMMAND set       -> controller can select/reserve jobs
#  2. NOWAY_DISPATCH_JOB_ID set        -> only that explicit smoke job (first trial)
#  3. NOWAY_DISPATCH_SMOKE_ONLY=0 + rollout cutoff -> new uploads auto-admitted
set -eu

WORKDIR=${NOWAY_DISPATCH_WORKDIR:-/opt/noway/backend}
VENV=${NOWAY_DISPATCH_VENV:-/opt/noway/venv}

# Worker token: provided by systemd LoadCredential as a root-only runtime file.
# It is exported to the worker child only, never written to disk or logs.
if [ -n "${CREDENTIALS_DIRECTORY:-}" ] && [ -f "$CREDENTIALS_DIRECTORY/worker-token" ]; then
    NOWAY_WORKER_TOKEN=$(cat "$CREDENTIALS_DIRECTORY/worker-token")
    export NOWAY_WORKER_TOKEN
fi

cd "$WORKDIR"
exec "$VENV/bin/python" -m app.dispatcher
