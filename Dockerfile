# syntax=docker/dockerfile:1.7

ARG PYTHON_IMAGE=python:3.14.11-slim-bookworm@sha256:b295aff0442bf828c71e01c8e6f4eab2076635fd84acc31099132efda6baffb7

FROM ghcr.io/astral-sh/uv:0.13.14@sha256:c27ad011934a5ce853963fef628d402706dac38f6621bf9ccdae416e8fb225e8 AS uv
FROM ${PYTHON_IMAGE} AS builder

COPY --from=uv /uv /uvx /bin/

ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PROJECT_ENVIRONMENT=/opt/venv

WORKDIR /app

# Install only locked production dependencies (ONNX Runtime, no PyTorch).
# Application source is copied in the runtime stage, so dependency layers
# remain cacheable across code changes.
COPY pyproject.toml uv.lock ./
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --frozen --no-dev --no-install-project

# Fetch the pinned ONNX model with the standard library only. The manifest
# pins the Hugging Face revision and the SHA-256 of every file, so this layer
# is invalidated only when the manifest changes.
FROM ${PYTHON_IMAGE} AS model

ARG EMBEDDING_VARIANT=onnx-qint8
ARG EMBEDDING_MODEL_PATH=/opt/models/multilingual-e5-small

WORKDIR /build
COPY app/__init__.py app/model_manifest.py ./app/
RUN python -m app.model_manifest --download "${EMBEDDING_MODEL_PATH}" --variant "${EMBEDDING_VARIANT}"

FROM ${PYTHON_IMAGE} AS runtime

# Apply Debian security fixes released after the pinned Python image was built.
RUN apt-get update \
    && apt-get install --yes --no-install-recommends --only-upgrade \
        bsdutils \
        libblkid1 \
        libmount1 \
        libpam-modules \
        libpam-modules-bin \
        libpam-runtime \
        libpam0g \
        libsmartcols1 \
        libuuid1 \
        mount \
        util-linux \
        util-linux-extra \
    && rm -rf /var/lib/apt/lists/*

# Dependencies are installed in the builder. Do not ship unused installers
# or ensurepip's bundled wheel with their separate vendored dependencies.
RUN python -m pip uninstall --yes pip \
    && python -c "import shutil, sysconfig; shutil.rmtree(sysconfig.get_path('stdlib') + '/ensurepip')"

ARG APP_VERSION=unknown
ARG BUILD_SHA=unknown
ARG IMAGE_TAG=unknown
ARG EMBEDDING_VARIANT=onnx-qint8
ARG EMBEDDING_MODEL_PATH=/opt/models/multilingual-e5-small

# Datadog tracing is opt-in: with DD_TRACE_ENABLED=true (set by CD when the
# Agent sidecar is deployed) uvicorn runs under ddtrace-run with ddtrace's
# normal defaults; otherwise the tracer is never started.
ENV PATH=/opt/venv/bin:$PATH \
    HOME=/home/app \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    APP_VERSION=${APP_VERSION} \
    BUILD_SHA=${BUILD_SHA} \
    IMAGE_TAG=${IMAGE_TAG} \
    DD_VERSION=${APP_VERSION} \
    DD_TRACE_ENABLED=false \
    EMBEDDING_VARIANT=${EMBEDDING_VARIANT} \
    EMBEDDING_MODEL_PATH=${EMBEDDING_MODEL_PATH} \
    EMBEDDING_OFFLINE=1

RUN groupadd --gid 10001 app \
    && useradd --uid 10001 --gid 10001 --no-log-init --create-home --home-dir /home/app app

WORKDIR /app

COPY --from=builder --chown=10001:10001 /opt/venv /opt/venv
COPY --from=model --chown=10001:10001 /opt/models /opt/models
COPY --chown=10001:10001 app/ ./app/

USER 10001:10001

EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
    CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=5)"]

CMD ["python", "-m", "app"]
