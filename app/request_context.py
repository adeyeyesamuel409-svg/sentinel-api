import logging
import time
import uuid
from contextvars import ContextVar

from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request

REQUEST_ID_HEADER = "X-Request-ID"
_request_id: ContextVar[str] = ContextVar("request_id", default="-")

access_logger = logging.getLogger("sentinel.access")


def get_request_id() -> str:
    return _request_id.get()


class RequestIdFilter(logging.Filter):
    def filter(self, record: logging.LogRecord) -> bool:
        record.request_id = get_request_id()
        return True


def _route_path(request: Request) -> str:
    route = request.scope.get("route")
    return getattr(route, "path", None) or "unmatched"


class RequestContextMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next):
        request_id = request.headers.get(REQUEST_ID_HEADER) or uuid.uuid4().hex
        token = _request_id.set(request_id)
        start = time.perf_counter()
        try:
            response = await call_next(request)
        except Exception:
            access_logger.exception(
                "request failed",
                extra={
                    "request_id": request_id,
                    "method": request.method,
                    "path": _route_path(request),
                    "client_ip": request.client.host if request.client else None,
                },
            )
            raise
        else:
            elapsed_ms = round((time.perf_counter() - start) * 1000, 2)
            response.headers[REQUEST_ID_HEADER] = request_id
            if request.url.path != "/metrics":
                status = response.status_code
                if status >= 500:
                    log_level = logging.ERROR
                    message = "request failed"
                elif status >= 400:
                    log_level = logging.WARNING
                    message = "request completed"
                else:
                    log_level = logging.INFO
                    message = "request completed"
                access_logger.log(
                    log_level,
                    message,
                    extra={
                        "request_id": request_id,
                        "method": request.method,
                        "path": _route_path(request),
                        "status": status,
                        "duration_ms": elapsed_ms,
                        "client_ip": request.client.host if request.client else None,
                    },
                )
            return response
        finally:
            _request_id.reset(token)
