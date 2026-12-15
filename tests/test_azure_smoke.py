"""Tests for scripts/azure/smoke.sh (Azure post-deploy smoke validator).

The HTTP checks are exercised against a local stub server; the Spark Connect
checks are exercised via AZURE_SMOKE_PYTHON, a stub that replaces the real
pyspark helper. Together they cover the positive path (all PASS, exit 0) and
the negative contract (dead endpoints / bad creds report FAIL, exit != 0,
without aborting the remaining checks).
"""

import http.server
import json
import os
import subprocess
import threading
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
SMOKE = REPO_ROOT / "scripts" / "azure" / "smoke.sh"
LAKEHOUSE = REPO_ROOT / "lakehouse"

ALL_CHECKS = ["uc-rest", "spark-connect", "mlflow", "airflow", "adls-roundtrip"]


class _SmokeHandler(http.server.BaseHTTPRequestHandler):
    """Serves canned responses for the UC / MLflow / Airflow health probes."""

    CATALOGS = {"catalogs": [{"name": "unity"}]}

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        routes = {
            "/api/2.1/unity-catalog/catalogs": self.CATALOGS,
            "/api/2.0/mlflow/experiments/search": {"experiments": []},
            "/api/v2/monitor/health": {"metadatabase": {"status": "healthy"}},
        }
        payload = routes.get(path)
        if payload is None:
            self.send_response(404)
            self.end_headers()
            return
        body = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class _NoUnityHandler(_SmokeHandler):
    CATALOGS = {"catalogs": [{"name": "spark_catalog"}]}


@pytest.fixture
def stub_server():
    server = http.server.HTTPServer(("127.0.0.1", 0), _SmokeHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{server.server_address[1]}"
    server.shutdown()
    thread.join(timeout=5)


@pytest.fixture
def no_unity_server():
    server = http.server.HTTPServer(("127.0.0.1", 0), _NoUnityHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{server.server_address[1]}"
    server.shutdown()
    thread.join(timeout=5)


@pytest.fixture
def stub_python(tmp_path):
    """A stand-in interpreter for smoke_spark.py.

    Exits 1 when STUB_HELPER_FAIL=1, otherwise echoes plausible helper output.
    """
    stub = tmp_path / "stub-python"
    stub.write_text(
        "#!/usr/bin/env bash\n"
        'if [ "${STUB_HELPER_FAIL:-0}" = "1" ]; then\n'
        '    echo "stub: simulated spark failure" >&2\n'
        "    exit 1\n"
        "fi\n"
        'case "${2:-}" in\n'
        '  catalogs) echo "catalogs: spark_catalog, unity, iceberg" ;;\n'
        "  adls-roundtrip)\n"
        '    echo "wrote and read back 5 rows"\n'
        '    echo "SMOKE_ADLS_PATH=abfs://warehouse@fakeacct.dfs.core.windows.net/smoke-tests/roundtrip"\n'
        "    ;;\n"
        "  *) exit 2 ;;\n"
        "esac\n"
    )
    stub.chmod(0o755)
    return stub


def _smoke_env(tmp_path, stub_python, base_url=None, **overrides):
    """Build a minimal env for running smoke.sh against the stub server.

    AZURE_SMOKE_ROOT points at an empty dir so no real .env/.env.azure is
    picked up; endpoints come from explicit variables (or .env.azure when a
    test writes one into that root).
    """
    root = tmp_path / "smoke-root"
    root.mkdir(exist_ok=True)
    env = {
        "PATH": os.environ["PATH"],
        "HOME": os.environ.get("HOME", str(tmp_path)),
        "AZURE_SMOKE_ROOT": str(root),
        "AZURE_SMOKE_PYTHON": str(stub_python),
        "UNITY_CATALOG_URI": base_url or "http://127.0.0.1:1",
        "MLFLOW_TRACKING_URI": base_url or "http://127.0.0.1:1",
        "AIRFLOW_UI_URL": base_url or "http://127.0.0.1:1",
        "LAKEHOUSE_SPARK_REMOTE": "sc://127.0.0.1:1/;use_ssl=false",
        "AZURE_STORAGE_ACCOUNT_NAME": "fakeacct",
        "AZURE_STORAGE_CONTAINER_NAME": "warehouse",
    }
    for key, value in overrides.items():
        if value is None:
            env.pop(key, None)
        else:
            env[key] = str(value)
    return env


def _run(script, env, *args):
    return subprocess.run(
        ["bash", str(script), *args],
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=180,
    )


def test_smoke_all_checks_pass(stub_server, tmp_path, stub_python):
    env = _smoke_env(tmp_path, stub_python, base_url=stub_server)
    result = _run(SMOKE, env)

    assert result.returncode == 0, result.stdout + result.stderr
    for check in ALL_CHECKS:
        assert f"[PASS] {check}" in result.stdout
    assert "All 5 check(s) passed" in result.stdout
    assert "[FAIL]" not in result.stdout


def test_smoke_dead_endpoints_report_fail(tmp_path, stub_python):
    # Every HTTP endpoint closed (port 1) and the spark helper failing:
    # every check must report FAIL and the script must still run all five.
    env = _smoke_env(tmp_path, stub_python, base_url=None, STUB_HELPER_FAIL="1")
    result = _run(SMOKE, env)

    assert result.returncode != 0
    for check in ALL_CHECKS:
        assert f"[FAIL] {check}" in result.stdout
    assert "5 of 5 check(s) failed" in result.stdout


def test_smoke_missing_env_reports_fail_not_crash(tmp_path, stub_python):
    env = _smoke_env(
        tmp_path,
        stub_python,
        base_url=None,
        UNITY_CATALOG_URI=None,
        MLFLOW_TRACKING_URI=None,
        AIRFLOW_UI_URL=None,
        LAKEHOUSE_SPARK_REMOTE=None,
        AZURE_STORAGE_ACCOUNT_NAME=None,
    )
    result = _run(SMOKE, env)

    assert result.returncode != 0
    for check in ALL_CHECKS:
        assert f"[FAIL] {check}" in result.stdout
    assert "UNITY_CATALOG_URI is not set" in result.stdout
    assert "MLFLOW_TRACKING_URI is not set" in result.stdout
    assert "AIRFLOW_UI_URL is not set" in result.stdout
    assert "LAKEHOUSE_SPARK_REMOTE is not set" in result.stdout
    # The run must complete rather than die on the first missing variable.
    assert "check(s) failed" in result.stdout


def test_smoke_uc_catalog_missing_fails(no_unity_server, tmp_path, stub_python):
    env = _smoke_env(tmp_path, stub_python, base_url=no_unity_server)
    result = _run(SMOKE, env, "uc-rest")

    assert result.returncode != 0
    assert "[FAIL] uc-rest" in result.stdout
    assert "'unity' catalog not present" in result.stdout


def test_smoke_subset_of_checks(stub_server, tmp_path, stub_python):
    env = _smoke_env(tmp_path, stub_python, base_url=stub_server)
    result = _run(SMOKE, env, "uc-rest", "mlflow")

    assert result.returncode == 0, result.stdout + result.stderr
    assert "[PASS] uc-rest" in result.stdout
    assert "[PASS] mlflow" in result.stdout
    assert result.stdout.count("[PASS]") == 2
    assert "All 2 check(s) passed" in result.stdout


def test_smoke_reads_env_azure(stub_server, tmp_path, stub_python):
    # Values sourced from .env.azure under AZURE_SMOKE_ROOT, not exported vars.
    root = tmp_path / "smoke-root"
    root.mkdir(exist_ok=True)
    (root / ".env.azure").write_text(
        f"UNITY_CATALOG_URI={stub_server}\n"
        f"MLFLOW_TRACKING_URI={stub_server}\n"
        f"AIRFLOW_UI_URL={stub_server}\n"
    )
    env = _smoke_env(
        tmp_path,
        stub_python,
        base_url=None,
        UNITY_CATALOG_URI=None,
        MLFLOW_TRACKING_URI=None,
        AIRFLOW_UI_URL=None,
    )
    result = _run(SMOKE, env, "uc-rest", "mlflow", "airflow")

    assert result.returncode == 0, result.stdout + result.stderr
    for check in ("uc-rest", "mlflow", "airflow"):
        assert f"[PASS] {check}" in result.stdout


def test_smoke_unknown_check_rejected(tmp_path, stub_python):
    env = _smoke_env(tmp_path, stub_python)
    result = _run(SMOKE, env, "bogus")

    assert result.returncode == 2
    assert "Unknown check: bogus" in result.stderr


def test_lakehouse_profile_azure_test_delegates(stub_server, tmp_path, stub_python):
    # ./lakehouse --profile azure test must route to smoke.sh, and the CLI
    # must not clobber LAKEHOUSE_SPARK_REMOTE from the environment.
    env = _smoke_env(tmp_path, stub_python, base_url=stub_server)
    env["LAKEHOUSE_SPARK_REMOTE"] = "sc://fake-acaa:443/;use_ssl=true"
    env.pop("AZURE_SMOKE_ROOT")  # lakehouse passes the real repo root

    result = subprocess.run(
        ["bash", str(LAKEHOUSE), "--profile", "azure", "test"],
        cwd=REPO_ROOT,
        env=env,
        capture_output=True,
        text=True,
        check=False,
        timeout=180,
    )

    assert result.returncode == 0, result.stdout + result.stderr
    assert "AZURE POST-DEPLOY SMOKE TESTS" in result.stdout
    for check in ALL_CHECKS:
        assert f"[PASS] {check}" in result.stdout
    # export_spark_env must not clobber the profile-provided remote.
    assert "sc://fake-acaa:443" in result.stdout
    assert "sc://localhost:15002" not in result.stdout
