# Build from the repository root. Only the server enters the image.
# Defaults equal deploy/pins.env (server/tests/test_deploy_pins.py checks), so a host whose installed
# recap-deploy predates the pins (it passes no build args) still builds the pinned image.
ARG PYTHON_IMAGE=python:3.12.14-slim@sha256:78387bc3881b8273120a12ebe6c1ab22b018ccc2c9adf565ae1ac9b536e184ea
FROM ${PYTHON_IMAGE}
ARG UV_SHA256_AMD64=560b00403b9cf82e2ae7d6d680c6d54c3f5c709b3b6357e092059c5d4b682baa
ARG UV_SHA256_ARM64=c366847fc6260c3fa101be0a99ed1ac8613537ea3ec4fa6e4aac5d1a173945ec
ARG TARGETARCH
# SRVAUD1: get_audio decodes the server's own recordings (server_audio.py), with the worker's libopus (worker.Dockerfile).
ARG LIBOPUS_VERSION=1.5.2-2*
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_DISABLE_PIP_VERSION_CHECK=1
RUN apt-get update \
 && apt-get install -y --no-install-recommends "libopus0=${LIBOPUS_VERSION}" \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin recap
RUN install -d -o recap -g recap -m 0700 /run/recap-granite \
 && install -o recap -g recap -m 0600 /dev/null /run/recap-granite/.keep
WORKDIR /app/server
COPY server/pyproject.toml server/uv.lock ./
RUN case "$TARGETARCH" in amd64) UV_SHA256="$UV_SHA256_AMD64" ;; arm64) UV_SHA256="$UV_SHA256_ARM64" ;; *) exit 1 ;; esac \
 && pip download --no-cache-dir --no-deps 'uv==0.7.22' -d /tmp/uv \
 && echo "${UV_SHA256}  $(find /tmp/uv -type f)" | sha256sum --check --strict \
 && pip install --no-cache-dir /tmp/uv/* \
 && uv sync --frozen --no-dev --no-install-project \
 && pip uninstall -y uv && rm -rf /tmp/uv
ENV PATH="/app/server/.venv/bin:${PATH}"
COPY server/recap_server ./recap_server
USER recap
ENTRYPOINT ["python", "-m", "recap_server"]
CMD ["serve", "--host", "0.0.0.0", "--port", "8850"]
