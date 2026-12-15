# syntax=docker/dockerfile:1.7

# build deps
FROM python:3.11-slim-bookworm@sha256:ef56ae98435cc40d8a27020b0b32a9941515acd5840f0fba34858bb34dd362d1 AS build
WORKDIR /build
COPY app/requirements.txt .
RUN pip install --no-cache-dir --no-compile --target /deps -r requirements.txt \
 && find /deps -type d -name __pycache__ -prune -exec rm -rf {} + \
 && find /deps -type d -name tests -prune -exec rm -rf {} +

# runtime (python 3.11 to match the build stage)
FROM gcr.io/distroless/python3-debian12:nonroot@sha256:7d1042ce588ab97019fe95c24ffca7bc5a82ccdac572511d5e09bda4435c89c5

ARG VERSION=0.1.0
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown
LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small FastAPI service with Prometheus metrics and JSON logs" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.source="https://github.com/Tonmoy2208/careguide-assessment"

ENV PYTHONPATH=/deps \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PORT=8080 \
    APP_VERSION=${VERSION}

WORKDIR /app
COPY --from=build /deps /deps
COPY app/ /app/app/

USER 65532:65532
EXPOSE 8080

# no curl in distroless
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python3", "-c", "import os,urllib.request;urllib.request.urlopen('http://127.0.0.1:%s/health' % os.getenv('PORT','8080'), timeout=2)"]

ENTRYPOINT ["python3", "-m", "app.main"]
