import logging
import time

import uvicorn
from fastapi import FastAPI, HTTPException, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, CollectorRegistry, Counter, Histogram, generate_latest

from app.config import Settings
from app.logging_config import setup_logging

log = logging.getLogger("app")


def _route_path(request: Request) -> str:
    # route template, not the raw url (cardinality)
    route = request.scope.get("route")
    return route.path if route else "unmatched"


def create_app(settings: Settings) -> FastAPI:
    # separate registry so tests can create multiple apps
    registry = CollectorRegistry()
    requests_total = Counter(
        "http_requests_total", "Total HTTP requests", ["method", "path", "status"], registry=registry
    )
    errors_total = Counter(
        "http_request_errors_total",
        "HTTP requests that ended in a 5xx",
        ["method", "path"],
        registry=registry,
    )
    latency = Histogram(
        "http_request_duration_seconds",
        "HTTP request latency in seconds",
        ["method", "path"],
        buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5),
        registry=registry,
    )

    app = FastAPI(title="devops-task", version=settings.version, docs_url=None, redoc_url=None)

    @app.middleware("http")
    async def observe(request: Request, call_next):
        start = time.perf_counter()
        status = 500
        try:
            response = await call_next(request)
            status = response.status_code
            return response
        except Exception:
            log.exception("unhandled error", extra={"method": request.method, "path": request.url.path})
            raise
        finally:
            elapsed = time.perf_counter() - start
            path = _route_path(request)
            if path != "/metrics":
                requests_total.labels(request.method, path, str(status)).inc()
                latency.labels(request.method, path).observe(elapsed)
                if status >= 500:
                    errors_total.labels(request.method, path).inc()
                log.log(
                    logging.ERROR if status >= 500 else logging.INFO,
                    "request",
                    extra={
                        "method": request.method,
                        "path": path,
                        "status": status,
                        "duration_ms": round(elapsed * 1000, 2),
                    },
                )

    @app.get("/")
    def root():
        return {"message": "Hello from DevOps Task!", "status": "running", "version": settings.version}

    @app.get("/health")
    def health():
        return {"status": "ok"}

    @app.get("/metrics")
    def metrics():
        return Response(generate_latest(registry), media_type=CONTENT_TYPE_LATEST)

    if settings.enable_fault_endpoint:

        @app.get("/fault")
        def fault():
            raise HTTPException(status_code=500, detail="injected fault")

    return app


settings = Settings.from_env()
app = create_app(settings)

if __name__ == "__main__":
    setup_logging(settings.log_level)
    log.info("starting app env=%s version=%s port=%s", settings.environment, settings.version, settings.port)
    # uvicorn handles SIGTERM and drains requests
    uvicorn.run(
        app,
        host="0.0.0.0",
        port=settings.port,
        log_config=None,
        timeout_graceful_shutdown=20,
    )
