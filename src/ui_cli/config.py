"""Configuration management using pydantic-settings."""

import os
from pathlib import Path

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


def _get_config_files() -> tuple[str, ...]:
    """Get config files in priority order (first found wins).

    Priority:
      1. XDG config (~/.config/ui-cli/config)
      2. Home dotfile (~/.ui-cli.env)
      3. Project local (.env)
    """
    xdg_config = os.environ.get("XDG_CONFIG_HOME", str(Path.home() / ".config"))
    candidates = [
        Path(xdg_config) / "ui-cli" / "config",
        Path.home() / ".ui-cli.env",
        Path(".env"),
    ]
    # Return all existing files (pydantic-settings will use first match per variable)
    return tuple(str(p) for p in candidates if p.exists())


class Settings(BaseSettings):
    """Application settings loaded from environment variables."""

    model_config = SettingsConfigDict(
        env_prefix="UNIFI_",
        env_file=_get_config_files(),
        env_file_encoding="utf-8",
        extra="ignore",
    )

    # Site Manager API (cloud)
    api_key: str = Field(
        default="",
        description="UniFi API key for authentication",
    )
    api_url: str = Field(
        default="https://api.ui.com/v1",
        description="UniFi API base URL",
    )
    timeout: int = Field(
        default=15,
        description="Request timeout in seconds",
    )

    # Local Controller API
    controller_url: str = Field(
        default="",
        description="Local controller URL (e.g., https://192.168.1.1)",
    )
    controller_username: str = Field(
        default="",
        description="Local controller username",
    )
    controller_password: str = Field(
        default="",
        description="Local controller password",
    )
    controller_api_key: str = Field(
        default="",
        description=(
            "Local controller API key (UniFi OS Dashboard → Settings → Admins → API Keys). "
            "Env: UNIFI_CONTROLLER_API_KEY"
        ),
    )
    controller_site: str = Field(
        default="default",
        description="Site name for local controller",
    )
    controller_verify_ssl: bool = Field(
        default=False,
        description="Verify SSL certificates (disable for self-signed)",
    )

    # Optional, independently provisioned GET access. The protected key never enters Settings.
    network_read_key: str = Field(default="", repr=False, exclude=True)
    network_site_id: str = ""
    network_ca_file: str = ""

    @property
    def is_configured(self) -> bool:
        """Check if Site Manager API key is configured."""
        return bool(self.api_key)

    @property
    def is_local_configured(self) -> bool:
        """Check if local controller is configured.

        Accepts either:
        - controller_url + controller_api_key (API key auth, UniFi OS >= 5.0.3)
        - controller_url + controller_username + controller_password (legacy auth)
        """
        if not self.controller_url:
            return False
        if self.controller_api_key:
            return True
        return bool(self.controller_username and self.controller_password)

    @property
    def session_file(self) -> Path:
        """Path to session storage file."""
        config_dir = Path.home() / ".config" / "ui-cli"
        config_dir.mkdir(parents=True, exist_ok=True)
        return config_dir / "session.json"


# Global settings instance
settings = Settings()
