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

# Guard before loading worker credentials, touching Docker or launching Python.
case "${NOWAY_MAINTENANCE_HOLD-0}" in
    0) ;;
    1) exit 0 ;;
    *) echo "Invalid maintenance hold" >&2; exit 78 ;;
esac

WORKDIR=${NOWAY_DISPATCH_WORKDIR:-/opt/noway/backend}
VENV=${NOWAY_DISPATCH_VENV:-/opt/noway/venv}

# Worker token: provided by systemd LoadCredential as a root-only runtime file.
# It is exported to the worker child only, never written to disk or logs.
if [ -n "${CREDENTIALS_DIRECTORY:-}" ] && [ -f "$CREDENTIALS_DIRECTORY/worker-token" ]; then
    NOWAY_WORKER_TOKEN=$(cat "$CREDENTIALS_DIRECTORY/worker-token")
    export NOWAY_WORKER_TOKEN
fi

cd "$WORKDIR"

# A killed `docker run` client does not always stop its container. Reap the
# named worker first so a retry never collides with an orphan; ExecStopPost
# stops it if this dispatcher is terminated mid-job.
if command -v docker >/dev/null 2>&1; then
    docker rm -f "${NOWAY_WORKER_CONTAINER:-noway-worker}" >/dev/null 2>&1 || true
fi

exec "$VENV/bin/python" -m app.dispatcher
