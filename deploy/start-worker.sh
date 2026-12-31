#!/bin/bash
# Start or rebuild the voice worker (compose profile `worker`) for the release in /etc/recap/recap.env. Prints only status and numbers.
# Run on the host as root, with RECAP_SRC set to a full source tree (server/, deploy/, worker/) at the live
# release commit; see docs/SETUP.md, "Transcription and speaker labels on the server".
set -euo pipefail
: "${RECAP_SRC:?set RECAP_SRC to the source tree at the live release}"
REL=$(sed -n 's/^RECAP_RELEASE=//p' /etc/recap/recap.env | tail -1)
[[ "$REL" =~ ^[0-9a-f]{40}$ ]] || { echo "STOP: RECAP_RELEASE in recap.env is not a 40-hex commit"; exit 1; }
MODELS=/srv/recap-models
# The server's public address, for the health checks below (RECAP_PUBLIC_URL in recap.env, e.g. https://recap.example.com).
PUBLIC_URL=$(sed -n 's/^RECAP_PUBLIC_URL=//p' /etc/recap/recap.env | tail -1)
[[ "$PUBLIC_URL" =~ ^https://[A-Za-z0-9.-]+$ ]] || { echo "STOP: RECAP_PUBLIC_URL in recap.env must be https://<host>"; exit 1; }
PUBLIC_HOST=${PUBLIC_URL#https://}
# Cloud transcripts (OpenRouter) are off unless recap.env says RECAP_WORKER_CLOUD_ASR=openrouter
# (deploy/recap.env.example). Off: compose.yaml alone, and the worker keeps `network_mode: none`.
CLOUD=$(sed -n 's/^RECAP_WORKER_CLOUD_ASR=//p' /etc/recap/recap.env | tail -1 | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
CLOUD=${CLOUD:-off}
case "$CLOUD" in
  off) FILES=(-f deploy/compose.yaml) ;;
  openrouter) FILES=(-f deploy/compose.yaml -f deploy/compose.cloud-asr.yaml) ;;
  *) echo "STOP: RECAP_WORKER_CLOUD_ASR in recap.env must be off or openrouter"; exit 1 ;;
esac
if [[ $CLOUD == openrouter ]]; then
  SECRETS=$(sed -n 's/^RECAP_SECRETS_PATH=//p' /etc/recap/recap.env | tail -1)
  KEYFILE=${SECRETS:-/etc/recap/secrets}/openrouter.key
  [[ -f $KEYFILE ]] || { echo "STOP: cloud transcripts are on but $KEYFILE is missing"; exit 1; }
  [[ "$(stat -c '%u %a' "$KEYFILE")" == "10001 400" ]] || { echo "STOP: $KEYFILE must be owner 10001, mode 0400"; exit 1; }
fi
# An optional Mac speech relay (not included in this repository) runs before the provider when cloud transcripts
# are on, or serves speech and voices alone when RECAP_WORKER_CLOUD_ASR is off (no key, egress or provider call).
# Enable either mode with RECAP_STT_RELAY=on.
RELAY=$(sed -n 's/^RECAP_STT_RELAY=//p' /etc/recap/recap.env | tail -1 | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
RELAY=${RELAY:-off}
case "$RELAY" in
  off) ;;
  on)
    SECRETS=$(sed -n 's/^RECAP_SECRETS_PATH=//p' /etc/recap/recap.env | tail -1)
    [[ -f ${SECRETS:-/etc/recap/secrets}/stt-relay.json ]] || { echo "STOP: RECAP_STT_RELAY=on but stt-relay.json is missing"; exit 1; }
    FILES+=(-f deploy/compose.stt-relay.yaml) ;;
  *) echo "STOP: RECAP_STT_RELAY in recap.env must be off or on"; exit 1 ;;
esac
echo "cloud transcripts: $CLOUD, STT relay: $RELAY"
cd "$RECAP_SRC"
chmod -R go+rX "$RECAP_SRC"   # make the checkout readable by the container user even if uploaded with umask 077
dcw() { docker compose -p recap "${FILES[@]}" --env-file deploy/pins.env --env-file /etc/recap/recap.env --profile worker "$@"; }
started=no
cleanup() {
  rc=$?
  if [[ $rc -ne 0 && $started == yes ]]; then
    echo "FAILED (exit $rc): stopping and removing the worker"
    dcw stop worker >/dev/null 2>&1 || true
    dcw rm -f worker >/dev/null 2>&1 || true
    [[ $CLOUD == off ]] || { dcw stop stt-egress >/dev/null 2>&1 || true; dcw rm -f stt-egress >/dev/null 2>&1 || true; }
    echo "worker containers after cleanup: $(docker ps -a --filter name=recap-worker --format '{{.Names}}' | wc -l)"
  fi
  rm -rf /srv/recap-models.stage 2>/dev/null || true
}
trap cleanup EXIT

echo "== 1. build recap-worker:$REL"
t=$SECONDS
dcw build -q --no-cache worker 2>&1 | tail -3
docker image inspect "recap-worker:$REL" >/dev/null && echo "image built in $((SECONDS-t)) s, size $(docker image inspect -f '{{.Size}}' "recap-worker:$REL") bytes"

echo "== 2. models in $MODELS (worker/fetch_models.py, pinned SHA-256)"
verify() {
  docker run --rm --network none --entrypoint python -v "$MODELS:/models:ro" "recap-worker:$REL" -c \
    "from recap_worker.models import stamps; stamps('/models', roles=('asr-v2','segmentation','embedding')); print('models verified')"
}
if [[ -f $MODELS/manifest.json ]] && verify 2>/dev/null; then
  echo "models already present"
else
  [[ ! -e $MODELS ]] || { echo "STOP: $MODELS exists but does not verify"; exit 1; }
  t=$SECONDS
  install -d -o root -g root -m 0700 /srv/recap-models.stage
  docker run --rm --user 0:0 --entrypoint python \
    -v "$RECAP_SRC/worker/fetch_models.py:/fetch/fetch_models.py:ro" -v /srv/recap-models.stage:/out \
    "recap-worker:$REL" /fetch/fetch_models.py /out/recap-models 2>&1 | tail -2
  mv /srv/recap-models.stage/recap-models "$MODELS"
  chown -R root:root "$MODELS"; chmod 0755 "$MODELS"
  echo "fetched in $((SECONDS-t)) s, $(du -sm "$MODELS" | cut -f1) MiB"
  verify
fi

echo "== 3. start the worker"
started=yes
if [[ $CLOUD == openrouter ]]; then
  dcw up -d --no-deps --no-build stt-egress worker 2>&1 | tail -3
else
  dcw up -d --no-deps --no-build worker 2>&1 | tail -3
  # Off: nothing of an earlier "on" stays behind (no-ops when it was never on).
  docker rm -f recap-stt-egress-1 >/dev/null 2>&1 || true
  docker network rm recap-stt recap-stt-out >/dev/null 2>&1 || true
fi
sleep 75
W=recap-worker-1
echo "worker: $(docker inspect -f '{{.State.Status}} restarts={{.RestartCount}} oom={{.State.OOMKilled}} image={{.Config.Image}} user={{.Config.User}} net={{.HostConfig.NetworkMode}} mem={{.HostConfig.Memory}} swap={{.HostConfig.MemorySwap}} cpus={{.HostConfig.NanoCpus}} ro={{.HostConfig.ReadonlyRootfs}}' $W)"
[[ "$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' $W)" == "running 0" ]] || { echo "worker is not running cleanly"; exit 1; }
docker exec -i -e RECAP_CHECK_URL="$PUBLIC_URL" -e RECAP_CHECK_HOST="$PUBLIC_HOST" $W python - <<'PY'
import os
p = os.environ.get('RECAP_PROCESSING_MASTER_KEY_FILE', '')
print('key env names expected path:', p == '/run/recap-secrets/processing_master.key')
print('key exists:', os.path.isfile(p), 'readable:', os.access(p, os.R_OK), 'size:', os.path.getsize(p) if os.path.exists(p) else None)
from recap_server.config import Config
from recap_server.processing import keys
print('keys.available in worker:', keys.available(Config.from_env()))
from recap_worker.models import stamps
stamps('/models', roles=('asr-v2', 'segmentation', 'embedding'))
print('models verified in worker: True')
import urllib.request
try:
    urllib.request.urlopen(os.environ['RECAP_CHECK_URL'] + '/v1/health', timeout=3); print('network reachable: True')
except Exception:
    print('network reachable: False')
if os.environ.get('RECAP_WORKER_CLOUD_ASR') != 'openrouter':
    if os.environ.get('RECAP_STT_RELAY') == 'on':
        print('STT relay only: on, no cloud provider, key or egress used')
if os.environ.get('RECAP_WORKER_CLOUD_ASR') == 'openrouter':
    # Cloud transcripts on. No key and no audio are sent here: the model list is public.
    import http.client, json, ssl
    from recap_server.processing import cloud_asr
    try:
        cloud_asr.read_key(os.environ.get('RECAP_OPENROUTER_KEY_FILE', ''), '/srv/recap'); usable = True
    except cloud_asr.KeyUnavailable as e:
        usable = 'False (%s)' % e   # a condition, never key bytes
    print('cloud model:', os.environ.get('RECAP_OPENROUTER_STT_MODEL'), 'key file usable:', usable)
    host, port = os.environ['RECAP_STT_EGRESS'].rsplit(':', 1)
    def through(target, path):
        c = http.client.HTTPSConnection(host, int(port), timeout=15, context=ssl.create_default_context())
        c.set_tunnel(target, 443)
        try:
            c.request('GET', path); r = c.getresponse(); return r.status, r.read()
        except Exception as e:   # a failed check is printed, never fatal: the worker falls back to Parakeet
            return type(e).__name__ + ' ' + str(e).split('\n')[0][:60], b''
        finally:
            c.close()
    status, body = through('openrouter.ai', '/api/v1/models?output_modalities=transcription')
    try:
        ids = [m.get('id') for m in json.loads(body).get('data', [])] if status == 200 else []
    except ValueError:
        ids = []
    print('openrouter through egress:', status, 'model listed:', os.environ.get('RECAP_OPENROUTER_STT_MODEL') in ids)
    print('other host through egress (want 403):', through(os.environ['RECAP_CHECK_HOST'], '/v1/health')[0])
PY
[[ $CLOUD == off ]] || echo "stt-egress: $(docker inspect -f '{{.State.Status}} restarts={{.RestartCount}} user={{.Config.User}} ro={{.HostConfig.ReadonlyRootfs}} mounts={{len .Mounts}}' recap-stt-egress-1)"
logs=$(docker logs $W 2>&1)
echo "worker log lines: $(wc -l <<< "$logs"), ERROR: $(grep -c 'ERROR' <<< "$logs" || true), WARNING: $(grep -c 'WARNING' <<< "$logs" || true), Traceback: $(grep -c 'Traceback' <<< "$logs" || true)"
python3 - <<'PY'
import sqlite3, time
c = sqlite3.connect('file:/srv/recap/recap-server.sqlite?mode=ro', uri=True)
print('jobs by state:', dict(c.execute('SELECT state, COUNT(*) FROM processing_job GROUP BY state').fetchall()))
hb, paused, fails = c.execute('SELECT heartbeat_at, paused_until, consecutive_failures FROM processing_worker_state').fetchone()
print('heartbeat age s:', None if hb is None else round(time.time() - hb / 1000), 'paused:', paused is not None, 'failures:', fails)
PY
echo "== service"
echo "local health: $(curl -fsS --max-time 5 http://127.0.0.1:8850/v1/health || echo FAIL)"
echo "public health: $(curl -fsS --max-time 10 "$PUBLIC_URL/v1/health" || echo FAIL)"
echo "service: $(docker inspect -f '{{.State.Status}} health={{.State.Health.Status}} restarts={{.RestartCount}}' recap-service-1)"
docker stats --no-stream --format '{{.Name}} mem {{.MemUsage}} cpu {{.CPUPerc}}' recap-service-1 $W
free -m | awk 'NR==2{print "host mem MiB total", $2, "available", $7}'
df -h / | awk 'NR==2{print "disk / avail", $4, "use", $5}'
echo "OK: worker running"
