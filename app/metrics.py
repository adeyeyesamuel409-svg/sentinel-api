import time

from prometheus_client import (
    CONTENT_TYPE_LATEST,
    Counter,
    Gauge,
    Histogram,
    generate_latest,
)
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request
from starlette.responses import Response

REQUEST_COUNT = Counter(
    "http_requests_total",
    "Total HTTP requests.",
    ["method", "path", "status"],
)
REQUEST_LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds.",
    ["method", "path"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0),
)
DB_UP = Gauge("sentinel_db_up", "1 if the database is reachable, else 0.")
APP_INFO = Gauge(
    "sentinel_app_info",
    "Static application metadata.",
    ["version", "environment"],
)


_SEED_PATHS = {
    "/health": ("GET",),
    "/ready": ("GET",),
    "/api/items": ("GET", "POST"),
    "/api/items/{id}": ("GET", "PUT", "DELETE"),
    "/auth/login": ("POST",),
    "/auth/me": ("GET",),
    "/debug/latency": ("GET",),
    "/debug/error": ("GET",),
    "/debug/memory": ("GET",),
    "/debug/db-fail": ("GET",),
}
_SEED_STATUSES = ("200", "201", "204", "400", "401", "403", "404", "422", "500", "503")


def _seed_metrics() -> None:
    for path, methods in _SEED_PATHS.items():
        for method in methods:
            for status in _SEED_STATUSES:
                REQUEST_COUNT.labels(method, path, status).inc(0)
            REQUEST_LATENCY.labels(method, path)


_seed_metrics()


def _route_path(request: Request) -> str:
    route = request.scope.get("route")
    return getattr(route, "path", None) or "unmatched"


class MetricsMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next):
        if request.url.path == "/metrics":
            return await call_next(request)

        start = time.perf_counter()
        response = await call_next(request)
        elapsed = time.perf_counter() - start

        path = _route_path(request)
        REQUEST_COUNT.labels(request.method, path, str(response.status_code)).inc()
        REQUEST_LATENCY.labels(request.method, path).observe(elapsed)
        return response


def metrics_response() -> Response:
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)
