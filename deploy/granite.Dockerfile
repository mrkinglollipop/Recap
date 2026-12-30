# The Granite worker receives text over a UNIX socket. It has no database or credentials.
ARG PYTHON_IMAGE=python:3.12.14-slim@sha256:78387bc3881b8273120a12ebe6c1ab22b018ccc2c9adf565ae1ac9b536e184ea
FROM ${PYTHON_IMAGE}
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_DISABLE_PIP_VERSION_CHECK=1 \
    HF_HOME=/tmp/huggingface HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 \
    HF_HUB_DISABLE_TELEMETRY=1 TOKENIZERS_PARALLELISM=false \
    OMP_NUM_THREADS=2 OPENBLAS_NUM_THREADS=1 MKL_NUM_THREADS=2
RUN useradd --system --uid 10001 --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin recap \
 && install -d -o recap -g recap -m 0700 /run/recap-granite \
 && install -o recap -g recap -m 0600 /dev/null /run/recap-granite/.keep
WORKDIR /app/server
COPY deploy/granite-requirements.lock ./
RUN pip install --no-cache-dir --require-hashes --only-binary=:all: -r granite-requirements.lock \
 && pip check
COPY server/recap_server/__init__.py server/recap_server/granite_runtime.py \
     server/recap_server/granite_model.py server/recap_server/granite_worker.py ./recap_server/
USER recap
ENTRYPOINT ["python", "-m", "recap_server.granite_worker"]
