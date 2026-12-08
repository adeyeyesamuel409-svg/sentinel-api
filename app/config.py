from functools import lru_cache

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    app_name: str = "Sentinel API"
    app_version: str = "0.1.0"
    environment: str = "local"
    debug: bool = False
    database_url: str = "postgresql+psycopg2://sentinel:sentinel@db:5432/sentinel"
    secret_key: str = "dev-only-change-me"
    access_token_expire_minutes: int = 60
    demo_admin_username: str = "admin"
    demo_admin_password: str = "changeme"


@lru_cache
def get_settings() -> Settings:
    return Settings()


settings = get_settings()
