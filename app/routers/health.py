from fastapi import APIRouter, Response, status
from sqlalchemy import text

from app.db import readiness_engine
from app.metrics import DB_UP

router = APIRouter(tags=["health"])


@router.get("/health")
def health():
    return {"status": "ok"}


@router.get("/ready")
def ready(response: Response):
    try:
        with readiness_engine.connect() as conn:
            conn.execute(text("SELECT 1"))
    except Exception:
        DB_UP.set(0)
        response.status_code = status.HTTP_503_SERVICE_UNAVAILABLE
        return {"status": "not ready"}
    DB_UP.set(1)
    return {"status": "ready"}
