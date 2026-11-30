import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

from scripts.deploy_batch import create_state, run_state


REPOSITORY_ROOT = Path(__file__).resolve().parents[1]


def test_resume_skips_successful_jobs_and_retries_failed_archive(tmp_path, monkeypatch):
    deploy_log = tmp_path / "deploy.log"
    marker = tmp_path / "first-attempt"
    monkeypatch.setenv("DEPLOY_TEST_LOG", str(deploy_log))
    monkeypatch.setenv("DEPLOY_TEST_MARKER", str(marker))

    deploy_script = tmp_path / "fake-deploy.sh"
    deploy_script.write_text(
        """#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$DEPLOY_TEST_LOG"
echo '--> Checkpoint: target arsip lolos pemeriksaan dan siap diekstrak.'
if [[ "$1" == "archive.tar.gz" && ! -f "$DEPLOY_TEST_MARKER" ]]; then
  touch "$DEPLOY_TEST_MARKER"
  exit 1
fi
""",
        encoding="utf-8",
    )
    deploy_script.chmod(0o755)
    state_path = create_state(
        tmp_path / "queues",
        deploy_script,
        [
            {"target": "archive.tar.gz", "archive": True, "args": ["archive.tar.gz"]},
            {"target": "second-project", "args": ["second-project"]},
        ],
        options=["--force-import"],
    )

    assert run_state(state_path) == 1
    first_state = json.loads(state_path.read_text(encoding="utf-8"))
    assert [job["status"] for job in first_state["jobs"]] == ["failed", "success"]

    assert run_state(state_path) == 0
    final_state = json.loads(state_path.read_text(encoding="utf-8"))
    assert [job["status"] for job in final_state["jobs"]] == ["success", "success"]
    assert [job["attempts"] for job in final_state["jobs"]] == [2, 1]

    invocations = deploy_log.read_text(encoding="utf-8").splitlines()
    assert len(invocations) == 3
    assert invocations[0] == "archive.tar.gz --force-import"
    assert "--resume-existing" in invocations[2]
    assert "--replace-existing" not in invocations[2]
    assert invocations[1] == "second-project --force-import"
    assert "--force-import" in invocations[2]


def test_cancelled_deployment_can_be_resumed(tmp_path):
    marker = tmp_path / "first-attempt"
    deploy_script = tmp_path / "fake-deploy.sh"
    deploy_script.write_text(
        f"""#!/usr/bin/env bash
if [[ ! -f {marker} ]]; then
  touch {marker}
  sleep 30
fi
echo '--> Checkpoint: target project lolos pemeriksaan dan siap dideploy.'
""",
        encoding="utf-8",
    )
    deploy_script.chmod(0o755)
    state_path = create_state(
        tmp_path / "queues",
        deploy_script,
        [{"target": "project", "args": ["project"]}],
    )

    process = subprocess.Popen(
        [
            sys.executable,
            "-m",
            "scripts.deploy_batch",
            "run",
            "--state-file",
            str(state_path),
        ],
        cwd=REPOSITORY_ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        state = json.loads(state_path.read_text(encoding="utf-8"))
        if state.get("status") == "running" and marker.exists():
            break
        if process.poll() is not None:
            raise AssertionError("Deployment worker exited before cancellation.")
        time.sleep(0.05)
    else:
        process.kill()
        raise AssertionError("Deployment worker did not start in time.")

    state_path.with_suffix(".cancel").touch()
    os.kill(process.pid, signal.SIGTERM)
    assert process.wait(timeout=10) == 130

    cancelled_state = json.loads(state_path.read_text(encoding="utf-8"))
    assert cancelled_state["status"] == "cancelled"
    assert cancelled_state["jobs"][0]["status"] == "pending"
    assert cancelled_state["pid"] is None

    assert run_state(state_path) == 0
    resumed_state = json.loads(state_path.read_text(encoding="utf-8"))
    assert resumed_state["status"] == "success"
    assert resumed_state["jobs"][0]["attempts"] == 2
