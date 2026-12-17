"""Host clang environment sanitization for macOS unit tests."""

import os
from typing import Dict

APPLE_DEVICE_TARGET_ENV_VARS = (
    "IPHONEOS_DEPLOYMENT_TARGET",
    "TVOS_DEPLOYMENT_TARGET",
    "WATCHOS_DEPLOYMENT_TARGET",
    "XROS_DEPLOYMENT_TARGET",
    "SDKROOT",
)


def sanitize_host_clang_env() -> None:
    """Strip mobile deployment/SDK overrides so host clang targets macOS cleanly."""
    for key in APPLE_DEVICE_TARGET_ENV_VARS:
        os.environ.pop(key, None)


def clean_host_env() -> Dict[str, str]:
    """Return a copy of os.environ without iOS/tvOS/watchOS/xrOS target overrides."""
    env = os.environ.copy()
    for key in APPLE_DEVICE_TARGET_ENV_VARS:
        env.pop(key, None)
    return env
