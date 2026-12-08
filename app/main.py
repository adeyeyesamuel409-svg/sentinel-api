import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI
from sqlalchemy import select

from app.config import settings
from app.db import Base, SessionLocal, engine
from app.logging_conf import configure_logging
from app.metrics import APP_INFO, DB_UP, MetricsMiddleware, metrics_response
from app.models import User
from app.request_context import RequestContextMiddleware
from app.routers import auth, debug, health, items
from app.security import hash_password

configure_logging(
    "DEBUG" if settings.debug else "INFO",
    service="sentinel-api",
    version=settings.app_version,
    environment=settings.environment,
)
logger = logging.getLogger("sentinel")


def seed_admin() -> None:
    with SessionLocal() as db:
        existing = db.scalar(
            select(User).where(User.username == settings.demo_admin_username)
        )
        if existing is None:
            db.add(
                User(
                    username=settings.demo_admin_username,
                    password_hash=hash_password(settings.demo_admin_password),
                )
            )
            db.commit()
            logger.info("Seeded demo admin user '%s'", settings.demo_admin_username)


@asynccontextmanager
async def lifespan(app: FastAPI):
    try:
        Base.metadata.create_all(bind=engine)
        seed_admin()
        DB_UP.set(1)
        APP_INFO.labels(
            version=settings.app_version,
            environment=settings.environment,
        ).set(1)
    except Exception:
        DB_UP.set(0)
        logger.exception("Application startup failed")
        raise
    yield


app = FastAPI(title=settings.app_name, lifespan=lifespan)
app.add_middleware(MetricsMiddleware)
app.add_middleware(RequestContextMiddleware)

app.include_router(health.router)
app.include_router(items.router)
app.include_router(auth.router)
app.include_router(debug.router)


@app.get("/metrics", include_in_schema=False)
def metrics():
    return metrics_response()
