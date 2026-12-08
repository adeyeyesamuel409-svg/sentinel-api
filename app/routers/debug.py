import time

from fastapi import APIRouter, HTTPException, Query

from app.config import settings

router = APIRouter(prefix="/debug", tags=["debug"])


def _ensure_debug() -> None:
    if not settings.debug:
        raise HTTPException(status_code=404, detail="Not found")


@router.get("/latency")
def latency(ms: int = Query(default=1000, ge=0, le=60000)):
    _ensure_debug()
    time.sleep(ms / 1000)
    return {"slept_ms": ms}


@router.get("/error")
def error():
    _ensure_debug()
    raise HTTPException(status_code=500, detail="Intentional debug error")


@router.get("/memory")
def memory(
    mb: int = Query(default=100, ge=1, le=4096),
    hold_seconds: int = Query(default=30, ge=0, le=600),
    fill: bool = Query(default=False),
):
    _ensure_debug()
    if fill:
        chunks = [bytearray([0x41]) * (1024 * 1024) for _ in range(mb)]
    else:
        chunks = [bytearray(1024 * 1024) for _ in range(mb)]
    time.sleep(hold_seconds)
    return {
        "allocated_mb": mb,
        "held_seconds": hold_seconds,
        "chunks": len(chunks),
        "filled": fill,
    }


@router.get("/db-fail")
def db_fail():
    _ensure_debug()
    from sqlalchemy import text

    from app.db import SessionLocal

    session = SessionLocal()
    try:
        session.execute(text("SELECT * FROM table_that_does_not_exist"))
    finally:
        session.close()
    return {"status": "unreachable"}
