import json
import logging

import pytest
from fastapi.testclient import TestClient

from app.config import Settings
from app.main import create_app


def make_settings(**kw):
    base = dict(port=8000, log_level="INFO", environment="test", version="9.9.9", enable_fault_endpoint=True)
    return Settings(**{**base, **kw})


@pytest.fixture()
def client():
    return TestClient(create_app(make_settings()), raise_server_exceptions=False)


def test_root(client):
    r = client.get("/")
    assert r.status_code == 200
    assert r.json() == {"message": "Hello from DevOps Task!", "status": "running", "version": "9.9.9"}


def test_health(client):
    r = client.get("/health")
    assert r.status_code == 200
    assert r.json()["status"] == "ok"


def test_metrics_exposes_required_series(client):
    client.get("/")
    client.get("/fault")
    body = client.get("/metrics").text
    assert 'http_requests_total{method="GET",path="/",status="200"}' in body
    assert 'http_request_errors_total{method="GET",path="/fault"} 1.0' in body
    assert "http_request_duration_seconds_bucket" in body


def test_unknown_path_has_bounded_label(client):
    client.get("/does/not/exist/123")
    assert 'path="unmatched"' in client.get("/metrics").text


def test_fault_endpoint_disabled_by_default():
    c = TestClient(create_app(make_settings(enable_fault_endpoint=False)))
    assert c.get("/fault").status_code == 404


def test_json_log_format():
    from app.logging_config import JsonFormatter

    rec = logging.LogRecord("app", logging.INFO, __file__, 1, "request", None, None)
    rec.path, rec.status = "/", 200
    out = json.loads(JsonFormatter().format(rec))
    assert out["level"] == "info" and out["path"] == "/" and out["status"] == 200


def test_config_from_env(monkeypatch):
    monkeypatch.setenv("PORT", "1234")
    monkeypatch.setenv("LOG_LEVEL", "debug")
    monkeypatch.setenv("APP_ENV", "staging")
    from app.config import Settings

    s = Settings.from_env()
    assert (s.port, s.log_level, s.environment) == (1234, "DEBUG", "staging")


def test_setup_logging_emits_json(capsys):
    from app.logging_config import setup_logging

    setup_logging("INFO")
    logging.getLogger("app").info("hello")
    assert json.loads(capsys.readouterr().out.strip().splitlines()[-1])["msg"] == "hello"


def test_json_log_includes_exception():
    from app.logging_config import JsonFormatter

    try:
        raise ValueError("boom")
    except ValueError:
        import sys

        rec = logging.LogRecord("app", logging.ERROR, __file__, 1, "x", None, sys.exc_info())
    assert "ValueError: boom" in json.loads(JsonFormatter().format(rec))["exc"]


def test_unhandled_exception_counts_as_error():
    app = create_app(make_settings())

    @app.get("/crash")
    def crash():
        raise RuntimeError("crash")

    c = TestClient(app, raise_server_exceptions=False)
    assert c.get("/crash").status_code == 500
    assert 'http_request_errors_total{method="GET",path="/crash"} 1.0' in c.get("/metrics").text
