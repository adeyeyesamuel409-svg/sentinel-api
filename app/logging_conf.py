import logging
import sys
from datetime import datetime, timezone

from pythonjsonlogger.json import JsonFormatter

from app.request_context import RequestIdFilter, get_request_id


class JsonLogFormatter(JsonFormatter):
    def add_fields(self, log_record, record, message_dict):
        super().add_fields(log_record, record, message_dict)
        log_record["timestamp"] = datetime.now(timezone.utc).isoformat()
        log_record["level"] = record.levelname
        log_record["logger"] = record.name
        log_record["request_id"] = getattr(record, "request_id", None) or get_request_id()


def configure_logging(
    level: str = "INFO",
    *,
    service: str = "sentinel-api",
    version: str = "0.0.0",
    environment: str = "local",
) -> None:
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(
        JsonLogFormatter(
            "%(message)s",
            static_fields={
                "service": service,
                "version": version,
                "environment": environment,
            },
        )
    )
    handler.addFilter(RequestIdFilter())

    root = logging.getLogger()
    root.handlers = [handler]
    root.setLevel(level)

    for name in ("uvicorn", "uvicorn.error"):
        logger = logging.getLogger(name)
        logger.handlers = [handler]
        logger.propagate = False
        logger.setLevel(level)

    uvicorn_access = logging.getLogger("uvicorn.access")
    uvicorn_access.handlers = []
    uvicorn_access.propagate = False
    uvicorn_access.disabled = True
