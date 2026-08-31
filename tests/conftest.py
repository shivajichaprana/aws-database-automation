"""Shared fixtures for the failover-drill test suite.

The handler is loaded from its source path rather than imported as a package,
because it ships as a flat Lambda bundle with no package metadata and no
importable name. Loading it explicitly keeps the tests reading exactly the file
that is deployed, so a rename or a move fails here rather than silently testing
nothing.

Every test runs fully offline. The handler builds its boto3 clients lazily
through a cache, which is the seam the fakes are injected at, and the credential
fixture below guarantees that a call which escapes the fakes fails loudly
instead of reaching a real account.
"""

from __future__ import annotations

import importlib.util
import sys
from pathlib import Path
from types import ModuleType
from typing import Iterator

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
HANDLER_PATH = REPO_ROOT / "lambda" / "failover-tester" / "handler.py"
TEMPLATE_PATH = (
    REPO_ROOT / "modules" / "failover-testing" / "state-machine.asl.json.tftpl"
)

# Environment variables the handler reads. Cleared before every test so one
# test's environment cannot leak into another's, and so a default under test is
# genuinely the default.
HANDLER_ENV_VARS = (
    "CLUSTER_IDENTIFIER",
    "ALLOW_FAILOVER",
    "TARGET_INSTANCE",
    "MINIMUM_MEMBERS",
    "MAX_POLL_ATTEMPTS",
    "METRIC_NAMESPACE",
    "SNS_TOPIC_ARN",
    "LOG_LEVEL",
)


def _load_handler() -> ModuleType:
    if not HANDLER_PATH.is_file():
        raise AssertionError(f"handler not found at {HANDLER_PATH}")
    spec = importlib.util.spec_from_file_location("failover_tester_handler", HANDLER_PATH)
    if spec is None or spec.loader is None:
        raise AssertionError(f"could not build an import spec for {HANDLER_PATH}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


@pytest.fixture(scope="session")
def handler_module() -> ModuleType:
    return _load_handler()


@pytest.fixture(autouse=True)
def _no_real_credentials(monkeypatch: pytest.MonkeyPatch) -> None:
    """Make an unmocked AWS call fail rather than succeed against an account."""
    monkeypatch.setenv("AWS_ACCESS_KEY_ID", "testing")
    monkeypatch.setenv("AWS_SECRET_ACCESS_KEY", "testing")
    monkeypatch.setenv("AWS_SESSION_TOKEN", "testing")
    monkeypatch.setenv("AWS_DEFAULT_REGION", "us-east-1")
    monkeypatch.delenv("AWS_PROFILE", raising=False)


@pytest.fixture(autouse=True)
def clean_handler_env(monkeypatch: pytest.MonkeyPatch) -> None:
    for name in HANDLER_ENV_VARS:
        monkeypatch.delenv(name, raising=False)


@pytest.fixture(autouse=True)
def reset_clients(handler_module: ModuleType) -> Iterator[None]:
    """Empty the client cache around every test.

    Without this a fake injected by one test would be reused by the next, which
    would turn an assertion about a call into an assertion about test ordering.
    """
    handler_module._CLIENTS.clear()
    yield
    handler_module._CLIENTS.clear()


@pytest.fixture
def asl_template() -> str:
    if not TEMPLATE_PATH.is_file():
        raise AssertionError(f"state machine definition not found at {TEMPLATE_PATH}")
    return TEMPLATE_PATH.read_text(encoding="utf-8")


@pytest.fixture
def repo_root() -> Path:
    return REPO_ROOT


def pytest_report_header(config: pytest.Config) -> str:  # noqa: ARG001
    return f"failover-drill suite: handler={HANDLER_PATH.relative_to(REPO_ROOT)} (offline)"
