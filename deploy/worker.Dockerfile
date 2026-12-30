# Stage-1 voice worker (contract section 8). Build from the repository root:
#   docker build -f deploy/worker.Dockerfile -t recap-worker:<release> .
# Holds the server package (for track 1.4's `recap_server.processing.worker`) and the inference
# package `worker/recap_worker`. No models: they live in a read-only folder mounted at /models
# (`worker/fetch_models.py`, default /srv/recap/models on the host), so the image stays small and a
# deploy never downloads 560 MB again. Defaults equal deploy/pins.env, as in server.Dockerfile.
ARG PYTHON_IMAGE=python:3.12.14-slim@sha256:78387bc3881b8273120a12ebe6c1ab22b018ccc2c9adf565ae1ac9b536e184ea
FROM ${PYTHON_IMAGE}
ARG UV_SHA256_AMD64=560b00403b9cf82e2ae7d6d680c6d54c3f5c709b3b6357e092059c5d4b682baa
ARG UV_SHA256_ARM64=c366847fc6260c3fa101be0a99ed1ac8613537ea3ec4fa6e4aac5d1a173945ec
# Debian 13 package; the phone decodes with the same libopus 1.5 line.
ARG LIBOPUS_VERSION=1.5.2-2*
ARG TARGETARCH
# The production image takes only the worker extra. The compare, diagnose and bake-off images add PyAV
# (the `benchmark` extra) to decode the mirror's AAC: --build-arg WORKER_EXTRAS="--extra worker --extra benchmark"
ARG WORKER_EXTRAS="--extra worker"
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_DISABLE_PIP_VERSION_CHECK=1
RUN apt-get update \
 && apt-get install -y --no-install-recommends "libopus0=${LIBOPUS_VERSION}" \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin recap
WORKDIR /app/server
COPY server/pyproject.toml server/uv.lock ./
RUN case "$TARGETARCH" in amd64) UV_SHA256="$UV_SHA256_AMD64" ;; arm64) UV_SHA256="$UV_SHA256_ARM64" ;; *) exit 1 ;; esac \
 && pip download --no-cache-dir --no-deps 'uv==0.7.22' -d /tmp/uv \
 && echo "${UV_SHA256}  $(find /tmp/uv -type f)" | sha256sum --check --strict \
 && pip install --no-cache-dir /tmp/uv/* \
 && uv sync --frozen --no-dev --no-install-project ${WORKER_EXTRAS} \
 && pip uninstall -y uv && rm -rf /tmp/uv /root/.cache
COPY server/recap_server ./recap_server
COPY worker/recap_worker /app/worker/recap_worker
COPY worker/benchmark.py worker/compare_mirror.py /app/worker/
ENV PATH="/app/server/.venv/bin:${PATH}" \
    PYTHONPATH="/app/server:/app/worker" \
    RECAP_WORKER_MODELS=/models \
    RECAP_WORKER_THREADS=2 \
    RECAP_WORKER_IN_CONTAINER=1 \
    OMP_NUM_THREADS=2
USER recap
# Every model thread starts at the lowest CPU priority (contract 8.2).
ENTRYPOINT ["nice", "-n", "19", "python", "-m"]
CMD ["recap_server.processing.worker"]
