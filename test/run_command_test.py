"""Check command dispatch without contacting graph DB or Elasticsearch."""

import os
from pathlib import Path
import shutil
import subprocess
import sys


DISPATCHER = Path(__file__).resolve().parents[1] / "bin/run_command.sh"


def run_dispatcher(tmp_path, *args):
    script = tmp_path / "bin" / "run_command.sh"
    script.parent.mkdir(exist_ok=True)
    for name in ("run_command.sh", "ops-common.sh", "process_supervisor.py", "process_exec.sh"):
        shutil.copy2(DISPATCHER.parent / name, script.parent / name)
    (tmp_path / "Makefile").write_text("VERSION=testing\n")
    metadata = script.parent / "metadata.sh"
    metadata.write_text('#!/bin/bash\nprintf "%s\\n" "$@" > "$CAPTURE_FILE"\n', encoding="utf-8", newline="\n")
    metadata.chmod(0o755)
    java = tmp_path / "java"
    java.write_text("#!/bin/bash\nexit 0\n", encoding="utf-8", newline="\n")
    java.chmod(0o755)
    capture = tmp_path / "metadata-args"
    startup = tmp_path / "startup.sh"
    startup.write_text('export PATH="$(cd -- "$DISPATCHER_TEST_TOOLS" && pwd):$PATH"\n',
                       encoding="utf-8", newline="\n")
    env = dict(os.environ, CAPTURE_FILE=str(capture), DISPATCHER_TEST_TOOLS=str(tmp_path),
               BASH_ENV=str(startup), EVS_OPS_HOME=str(tmp_path),
               OPS_STATE_DIR=str(tmp_path / "state"), OPS_PYTHON=sys.executable,
               OPS_BASH=os.environ.get("OPS_BASH", "bash"), APP_HOME=str(tmp_path / "no config"))
    env.pop("GRAPH_DB_URL", None)
    env.pop("EVS_OPS_LOCK_TOKEN", None)
    env.pop("JAVA_HOME", None)
    result = subprocess.run([env["OPS_BASH"], str(script), "--noconfig", *args],
                            env=env, capture_output=True, text=True, timeout=30)
    return result, capture


def test_metadata_receives_three_arguments(tmp_path):
    url = "https://wci1.s3.amazonaws.com/NCI/metadata.json"
    result, capture = run_dispatcher(tmp_path, "metadata", "ncim", "202608", url)
    assert result.returncode == 0, result.stderr
    assert capture.read_text().splitlines() == ["--noconfig", "ncim", "202608", url]


def test_unknown_command_fails(tmp_path):
    result, capture = run_dispatcher(tmp_path, "metadata ncim 202608 https://example.org/metadata.json")
    assert result.returncode != 0
    assert "Unknown command" in result.stderr
    assert not capture.exists()


def test_malformed_command_fails(tmp_path):
    result, capture = run_dispatcher(tmp_path, "metadata", "ncim", "202608")
    assert result.returncode != 0
    assert "Usage:" in result.stdout
    assert not capture.exists()


def test_single_word_command_still_works(tmp_path):
    result, _ = run_dispatcher(tmp_path, "print_env")
    assert result.returncode == 0, result.stderr
    assert "Printing Environment" in result.stdout


def test_single_word_command_rejects_extra_arguments(tmp_path):
    result, _ = run_dispatcher(tmp_path, "print_env", "unexpected")
    assert result.returncode != 0
    assert "does not accept arguments" in result.stderr
