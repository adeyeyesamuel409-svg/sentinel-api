import argparse
import getpass
import json
import os
import sys
import time
from datetime import datetime, timezone
from typing import Any

try:
    import requests
except ImportError as exc:
    raise SystemExit(
        "error: the 'requests' package is required; run "
        "'python -m pip install -r requirements-cli.txt'"
    ) from exc


CLI_VERSION = "0.1.0"
DEFAULT_API_URL = os.getenv("SENTINEL_API_URL", "http://localhost:8000")
DEFAULT_PROMETHEUS_URL = os.getenv("SENTINEL_PROMETHEUS_URL", "http://localhost:9090")
DEFAULT_LOKI_URL = os.getenv("SENTINEL_LOKI_URL", "http://localhost:3100")


class CliError(Exception):
    pass


def _add_common_options(parser: argparse.ArgumentParser, *, suppress: bool = False) -> None:
    def default(value: Any) -> Any:
        return argparse.SUPPRESS if suppress else value

    parser.add_argument(
        "--api-url",
        default=default(DEFAULT_API_URL),
        metavar="URL",
        help=f"Sentinel API base URL (default: {DEFAULT_API_URL})",
    )
    parser.add_argument(
        "--prometheus-url",
        default=default(DEFAULT_PROMETHEUS_URL),
        metavar="URL",
        help=f"Prometheus base URL (default: {DEFAULT_PROMETHEUS_URL})",
    )
    parser.add_argument(
        "--loki-url",
        default=default(DEFAULT_LOKI_URL),
        metavar="URL",
        help=f"Loki base URL (default: {DEFAULT_LOKI_URL})",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=default(10.0),
        metavar="SECONDS",
        help="HTTP timeout in seconds (default: 10)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        default=default(False),
        help="Print raw JSON",
    )


def _http(
    args: argparse.Namespace,
    method: str,
    path: str,
    *,
    base_url: str | None = None,
    **kwargs: Any,
) -> requests.Response:
    base = (base_url or args.api_url).rstrip("/")
    url = base + path
    try:
        return requests.request(method, url, timeout=args.timeout, **kwargs)
    except requests.RequestException as exc:
        raise CliError(f"{method} {url} failed: {exc}") from exc


def _detail(resp: requests.Response) -> str:
    try:
        data = resp.json()
    except ValueError:
        text = (resp.text or "").strip()
        return text[:300] if text else (resp.reason or "no details")
    if isinstance(data, dict):
        detail = data.get("detail")
        if detail is not None:
            return str(detail)
        return json.dumps(data, default=str)
    return str(data)


def _require_ok(resp: requests.Response, *, context: str) -> None:
    if resp.ok:
        return
    raise CliError(f"{context}: HTTP {resp.status_code} {_detail(resp)}")


def _emit_json(data: Any) -> None:
    print(json.dumps(data, indent=2, sort_keys=True, default=str))


def _parse_since(value: str) -> int:
    value = value.strip().lower()
    if value.isdigit():
        seconds = int(value)
        if seconds <= 0:
            raise argparse.ArgumentTypeError("duration must be positive")
        return seconds
    units = {"s": 1, "m": 60, "h": 3600, "d": 86400}
    if len(value) < 2 or value[-1] not in units:
        raise argparse.ArgumentTypeError("duration must look like 30s, 15m, 1h, or 2d")
    try:
        amount = int(value[:-1])
    except ValueError as exc:
        raise argparse.ArgumentTypeError("duration must look like 30s, 15m, 1h, or 2d") from exc
    if amount <= 0:
        raise argparse.ArgumentTypeError("duration must be positive")
    return amount * units[value[-1]]


def _print_item(item: dict[str, Any], *, prefix: str | None = None) -> None:
    if prefix:
        print(prefix)
    print(f"  id:          {item.get('id')}")
    print(f"  name:        {item.get('name')}")
    print(f"  description: {item.get('description') or '-'}")
    print(f"  created_at:  {item.get('created_at')}")


def _print_items(items: list[dict[str, Any]]) -> None:
    if not items:
        print("No items.")
        return
    name_width = max(len("NAME"), *(len(str(item.get("name", ""))) for item in items))
    desc_width = max(
        12,
        min(
            40,
            max(
                len("DESCRIPTION"),
                *(len(str(item.get("description") or "-")) for item in items),
            ),
        ),
    )
    header = f"{'ID':>4}  {'NAME':<{name_width}}  {'DESCRIPTION':<{desc_width}}  CREATED_AT"
    print(header)
    print("-" * len(header))
    for item in items:
        desc = str(item.get("description") or "-")
        if len(desc) > desc_width:
            desc = desc[: desc_width - 3] + "..."
        print(
            f"{item.get('id'):>4}  {str(item.get('name', '')):<{name_width}}  "
            f"{desc:<{desc_width}}  {item.get('created_at', '')}"
        )


def _print_alerts(alerts: list[dict[str, Any]]) -> None:
    if not alerts:
        print("No active alerts.")
        return
    for index, alert in enumerate(alerts):
        labels = alert.get("labels", {})
        annotations = alert.get("annotations", {})
        name = labels.get("alertname", "unknown")
        severity = labels.get("severity", "unknown")
        state = str(alert.get("state", "unknown")).upper()
        print(f"[{state}] {name} ({severity})")
        summary = annotations.get("summary") or annotations.get("description")
        if summary:
            print(f"  {summary}")
        active_at = alert.get("activeAt")
        if active_at:
            print(f"  activeAt: {active_at}")
        if index != len(alerts) - 1:
            print()


def _print_logs(payload: dict[str, Any], limit: int) -> None:
    result = payload.get("data", {}).get("result", [])
    entries: list[tuple[int, str]] = []
    for stream in result:
        for ts, line in stream.get("values", []):
            entries.append((int(ts), line))
    entries.sort(reverse=True)
    entries = entries[:limit]
    if not entries:
        print("No logs found.")
        return
    for ts, line in entries:
        dt = datetime.fromtimestamp(ts / 1_000_000_000, tz=timezone.utc)
        text = line if len(line) <= 300 else line[:297] + "..."
        print(f"{dt.strftime('%Y-%m-%d %H:%M:%S')}Z  {text}")


def cmd_health(args: argparse.Namespace) -> int:
    resp = _http(args, "GET", "/health")
    _require_ok(resp, context="health")
    data = resp.json()
    if args.json:
        _emit_json(data)
        return 0
    print(data.get("status", "ok"))
    return 0


def cmd_ready(args: argparse.Namespace) -> int:
    resp = _http(args, "GET", "/ready")
    if resp.status_code == 200:
        data = resp.json()
        if args.json:
            _emit_json(data)
            return 0
        print(data.get("status", "ready"))
        return 0
    if resp.status_code == 503:
        data = resp.json()
        if args.json:
            _emit_json(data)
            return 3
        print(data.get("status", "not ready"), file=sys.stderr)
        return 3
    _require_ok(resp, context="ready")
    return 0


def cmd_wait(args: argparse.Namespace) -> int:
    url = args.api_url.rstrip("/") + "/ready"
    print(f"waiting for {url} ...", flush=True)
    start = time.monotonic()
    while True:
        try:
            resp = _http(args, "GET", "/ready")
            if resp.status_code == 200:
                elapsed = time.monotonic() - start
                print(f"ready after {elapsed:.1f}s")
                return 0
        except CliError:
            pass
        elapsed = time.monotonic() - start
        if elapsed >= args.wait_timeout:
            print(f"not ready after {elapsed:.1f}s", file=sys.stderr)
            return 3
        time.sleep(args.interval)


def cmd_version(args: argparse.Namespace) -> int:
    data = {
        "cli_version": CLI_VERSION,
        "api_url": args.api_url,
        "prometheus_url": args.prometheus_url,
        "loki_url": args.loki_url,
    }
    if args.json:
        _emit_json(data)
        return 0
    print(f"sentinel {CLI_VERSION}")
    print(f"api        {args.api_url}")
    print(f"prometheus {args.prometheus_url}")
    print(f"loki       {args.loki_url}")
    return 0


def cmd_items_list(args: argparse.Namespace) -> int:
    resp = _http(args, "GET", "/api/items")
    _require_ok(resp, context="items list")
    items = resp.json()
    if args.json:
        _emit_json(items)
        return 0
    _print_items(items)
    return 0


def cmd_items_get(args: argparse.Namespace) -> int:
    resp = _http(args, "GET", f"/api/items/{args.item_id}")
    _require_ok(resp, context=f"item {args.item_id}")
    item = resp.json()
    if args.json:
        _emit_json(item)
        return 0
    _print_item(item)
    return 0


def cmd_items_create(args: argparse.Namespace) -> int:
    payload: dict[str, Any] = {"name": args.name}
    if args.description is not None:
        payload["description"] = args.description
    resp = _http(args, "POST", "/api/items", json=payload)
    _require_ok(resp, context="create item")
    item = resp.json()
    if args.json:
        _emit_json(item)
        return 0
    _print_item(item, prefix=f"Created item #{item['id']}.")
    return 0


def cmd_items_update(args: argparse.Namespace) -> int:
    payload: dict[str, Any] = {}
    if args.name is not None:
        payload["name"] = args.name
    if args.description is not None:
        payload["description"] = args.description
    if not payload:
        raise CliError("provide at least one of --name or --description")
    resp = _http(args, "PUT", f"/api/items/{args.item_id}", json=payload)
    _require_ok(resp, context=f"update item {args.item_id}")
    item = resp.json()
    if args.json:
        _emit_json(item)
        return 0
    _print_item(item, prefix=f"Updated item #{item['id']}.")
    return 0


def cmd_items_delete(args: argparse.Namespace) -> int:
    resp = _http(args, "DELETE", f"/api/items/{args.item_id}")
    if resp.status_code == 404:
        raise CliError(f"item {args.item_id} not found")
    if resp.status_code != 204:
        _require_ok(resp, context=f"delete item {args.item_id}")
    if args.json:
        _emit_json({"deleted": args.item_id})
        return 0
    print(f"Deleted item #{args.item_id}.")
    return 0


def cmd_login(args: argparse.Namespace) -> int:
    password = args.password
    if password is None:
        password = getpass.getpass("Password: ")
    resp = _http(
        args,
        "POST",
        "/auth/login",
        data={"username": args.username, "password": password},
    )
    _require_ok(resp, context="login")
    data = resp.json()
    if args.json:
        _emit_json(data)
        return 0
    print(data["access_token"])
    return 0


def cmd_me(args: argparse.Namespace) -> int:
    token = args.token
    if not token:
        raise CliError("no token; pass --token or set SENTINEL_TOKEN")
    resp = _http(
        args,
        "GET",
        "/auth/me",
        headers={"Authorization": f"Bearer {token}"},
    )
    _require_ok(resp, context="me")
    data = resp.json()
    if args.json:
        _emit_json(data)
        return 0
    print(f"id={data.get('id')} username={data.get('username')}")
    return 0


def cmd_debug_error(args: argparse.Namespace) -> int:
    resp = _http(args, "GET", "/debug/error")
    if resp.status_code == 500:
        if args.json:
            _emit_json({"status_code": 500, "detail": _detail(resp)})
            return 0
        print(f"HTTP 500 (expected): {_detail(resp)}")
        return 0
    print(f"HTTP {resp.status_code} (expected 500): {_detail(resp)}", file=sys.stderr)
    return 1


def cmd_debug_latency(args: argparse.Namespace) -> int:
    resp = _http(args, "GET", "/debug/latency", params={"ms": args.ms})
    _require_ok(resp, context="debug latency")
    data = resp.json()
    if args.json:
        _emit_json(data)
        return 0
    print(f"slept_ms={data.get('slept_ms')}")
    return 0


def cmd_debug_memory(args: argparse.Namespace) -> int:
    resp = _http(
        args,
        "GET",
        "/debug/memory",
        params={"mb": args.mb, "hold_seconds": args.hold_seconds},
    )
    _require_ok(resp, context="debug memory")
    data = resp.json()
    if args.json:
        _emit_json(data)
        return 0
    print(
        f"allocated_mb={data.get('allocated_mb')} "
        f"held_seconds={data.get('held_seconds')} chunks={data.get('chunks')}"
    )
    return 0


def cmd_debug_db_fail(args: argparse.Namespace) -> int:
    resp = _http(args, "GET", "/debug/db-fail")
    if resp.status_code >= 500:
        if args.json:
            _emit_json({"status_code": resp.status_code, "detail": _detail(resp)})
            return 0
        print(f"HTTP {resp.status_code} (expected failure): {_detail(resp)}")
        return 0
    print(f"HTTP {resp.status_code} (expected failure)", file=sys.stderr)
    return 1


def cmd_metrics(args: argparse.Namespace) -> int:
    resp = _http(args, "GET", "/metrics")
    _require_ok(resp, context="metrics")
    lines = resp.text.splitlines()
    if args.filter:
        lines = [line for line in lines if args.filter in line]
    if args.json:
        _emit_json({"metrics": lines})
        return 0
    if not lines:
        print("No matching metrics.")
        return 0
    print("\n".join(lines))
    return 0


def cmd_alerts(args: argparse.Namespace) -> int:
    resp = _http(args, "GET", "/api/v1/alerts", base_url=args.prometheus_url)
    _require_ok(resp, context="prometheus alerts")
    data = resp.json()
    if args.json:
        _emit_json(data)
        return 0
    _print_alerts(data.get("data", {}).get("alerts", []))
    return 0


def cmd_logs(args: argparse.Namespace) -> int:
    end_ns = int(time.time() * 1_000_000_000)
    start_ns = end_ns - args.since * 1_000_000_000
    params = {
        "query": args.query,
        "start": str(start_ns),
        "end": str(end_ns),
        "limit": str(args.limit),
        "direction": "backward",
    }
    resp = _http(
        args,
        "GET",
        "/loki/api/v1/query_range",
        base_url=args.loki_url,
        params=params,
    )
    _require_ok(resp, context="loki query")
    data = resp.json()
    if args.json:
        _emit_json(data)
        return 0
    _print_logs(data, args.limit)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="sentinel",
        description="Operator CLI for the Sentinel API.",
    )
    _add_common_options(parser)
    parser.add_argument("--version", action="version", version=f"%(prog)s {CLI_VERSION}")
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("health", help="Check liveness")
    _add_common_options(p, suppress=True)
    p.set_defaults(func=cmd_health)

    p = sub.add_parser("ready", help="Check readiness")
    _add_common_options(p, suppress=True)
    p.set_defaults(func=cmd_ready)

    p = sub.add_parser("wait", help="Wait for readiness")
    _add_common_options(p, suppress=True)
    p.add_argument("--interval", type=float, default=2.0, help="Seconds between checks")
    p.add_argument("--wait-timeout", type=float, default=60.0, help="Total seconds to wait")
    p.set_defaults(func=cmd_wait)

    p = sub.add_parser("version", help="Show CLI and endpoint versions")
    _add_common_options(p, suppress=True)
    p.set_defaults(func=cmd_version)

    items = sub.add_parser("items", help="Manage items")
    _add_common_options(items, suppress=True)
    items_sub = items.add_subparsers(dest="items_command", required=True)

    p = items_sub.add_parser("list", help="List items")
    _add_common_options(p, suppress=True)
    p.set_defaults(func=cmd_items_list)

    p = items_sub.add_parser("get", help="Get one item")
    _add_common_options(p, suppress=True)
    p.add_argument("item_id", type=int)
    p.set_defaults(func=cmd_items_get)

    p = items_sub.add_parser("create", help="Create an item")
    _add_common_options(p, suppress=True)
    p.add_argument("--name", required=True)
    p.add_argument("--description")
    p.set_defaults(func=cmd_items_create)

    p = items_sub.add_parser("update", help="Update an item")
    _add_common_options(p, suppress=True)
    p.add_argument("item_id", type=int)
    p.add_argument("--name")
    p.add_argument("--description")
    p.set_defaults(func=cmd_items_update)

    p = items_sub.add_parser("delete", help="Delete an item")
    _add_common_options(p, suppress=True)
    p.add_argument("item_id", type=int)
    p.set_defaults(func=cmd_items_delete)

    auth = sub.add_parser("auth", help="Authenticate")
    _add_common_options(auth, suppress=True)
    auth_sub = auth.add_subparsers(dest="auth_command", required=True)

    p = auth_sub.add_parser("login", help="Log in and print a token")
    _add_common_options(p, suppress=True)
    p.add_argument("--username", default=os.getenv("SENTINEL_USERNAME", "admin"))
    p.add_argument("--password")
    p.set_defaults(func=cmd_login)

    p = auth_sub.add_parser("me", help="Show the current user")
    _add_common_options(p, suppress=True)
    p.add_argument("--token", default=os.getenv("SENTINEL_TOKEN"))
    p.set_defaults(func=cmd_me)

    debug = sub.add_parser("debug", help="Trigger fault-injection endpoints")
    _add_common_options(debug, suppress=True)
    debug_sub = debug.add_subparsers(dest="debug_command", required=True)

    p = debug_sub.add_parser("error", help="Trigger an HTTP 500")
    _add_common_options(p, suppress=True)
    p.set_defaults(func=cmd_debug_error)

    p = debug_sub.add_parser("latency", help="Trigger latency")
    _add_common_options(p, suppress=True)
    p.add_argument("--ms", type=int, default=1000)
    p.set_defaults(func=cmd_debug_latency)

    p = debug_sub.add_parser("memory", help="Allocate memory")
    _add_common_options(p, suppress=True)
    p.add_argument("--mb", type=int, default=100)
    p.add_argument("--hold-seconds", type=int, default=30)
    p.set_defaults(func=cmd_debug_memory)

    p = debug_sub.add_parser("db-fail", help="Trigger a database failure")
    _add_common_options(p, suppress=True)
    p.set_defaults(func=cmd_debug_db_fail)

    p = sub.add_parser("metrics", help="Print Prometheus metrics")
    _add_common_options(p, suppress=True)
    p.add_argument("--filter", default="", help="Only print lines containing this text")
    p.set_defaults(func=cmd_metrics)

    p = sub.add_parser("alerts", help="List active Prometheus alerts")
    _add_common_options(p, suppress=True)
    p.set_defaults(func=cmd_alerts)

    p = sub.add_parser("logs", help="Query Loki logs")
    _add_common_options(p, suppress=True)
    p.add_argument(
        "--query",
        default='{service="sentinel-api"}',
        help='LogQL query (default: {service="sentinel-api"})',
    )
    p.add_argument(
        "--since",
        type=_parse_since,
        default=900,
        help="Look back window, e.g. 15m or 1h (default: 15m)",
    )
    p.add_argument("--limit", type=int, default=20, help="Max entries (default: 20)")
    p.set_defaults(func=cmd_logs)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except CliError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("interrupted", file=sys.stderr)
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
