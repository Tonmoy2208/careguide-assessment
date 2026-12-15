"""Config from env vars."""

import os
from dataclasses import dataclass


@dataclass(frozen=True)
class Settings:
    port: int
    log_level: str
    environment: str
    version: str
    enable_fault_endpoint: bool

    @classmethod
    def from_env(cls) -> "Settings":
        return cls(
            port=int(os.getenv("PORT", "8000")),
            log_level=os.getenv("LOG_LEVEL", "INFO").upper(),
            environment=os.getenv("APP_ENV", "local"),
            version=os.getenv("APP_VERSION", "0.1.0"),
            # for testing alerts/dashboards
            enable_fault_endpoint=os.getenv("ENABLE_FAULT_ENDPOINT", "false").lower() == "true",
        )
