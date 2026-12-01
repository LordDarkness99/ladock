import os
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
DESTROY_SCRIPT = ROOT / "destroy.sh"


class DestroyScriptTests(unittest.TestCase):
    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory()
        self.temp_path = Path(self.temp_dir.name)
        self.bin_dir = self.temp_path / "bin"
        self.app_dir = self.temp_path / "my-project_laravel"
        self.bin_dir.mkdir()
        self.app_dir.mkdir()
        (self.app_dir / "docker-compose.yml").write_text("services: {}\n", encoding="utf-8")
        (self.app_dir / ".docker-compose-db.yml").write_text("services: {}\n", encoding="utf-8")
        self.call_log = self.temp_path / "docker-calls.log"
        docker = self.bin_dir / "docker"
        docker.write_text(
            """#!/usr/bin/env bash
set -e
printf '%s\\n' "$*" >> "$DOCKER_CALL_LOG"
if [[ "$1" == "compose" && "$2" == "version" ]]; then
  exit 0
fi
if [[ "$1" == "compose" ]]; then
  exit 0
fi
if [[ "$1" == "ps" ]]; then
  printf '%s\\n' \\
    "my_project_laravel_app" \\
    "my_project_laravel_root_web_app" \\
    "my_project_laravel_db" \\
    "ladock_mysql"
  exit 0
fi
if [[ "$1" == "inspect" ]]; then
  printf '%s\\n' "my_project_laravel_app_stack"
  exit 0
fi
if [[ "$1" == "rm" ]]; then
  exit 0
fi
echo "Unexpected docker command: $*" >&2
exit 1
""",
            encoding="utf-8",
        )
        docker.chmod(0o755)
        self.env = os.environ.copy()
        self.env["PATH"] = f"{self.bin_dir}{os.pathsep}{self.env.get('PATH', '')}"
        self.env["DOCKER_CALL_LOG"] = str(self.call_log)

    def tearDown(self):
        self.temp_dir.cleanup()

    def run_destroy(self, *args):
        return subprocess.run(
            ["bash", str(DESTROY_SCRIPT), *map(str, args)],
            cwd=ROOT,
            env=self.env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_removes_only_application_compose_stack_and_app_containers(self):
        result = self.run_destroy(self.app_dir)

        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.call_log.read_text(encoding="utf-8").splitlines()
        self.assertIn(
            f"compose -f {self.app_dir}/docker-compose.yml "
            " -p my_project_laravel_app_stack down --remove-orphans".replace("  ", " "),
            calls,
        )
        self.assertNotIn(".docker-compose-db.yml", "\n".join(calls))
        self.assertNotIn("my_project_laravel_db", "\n".join(calls))
        self.assertNotIn("ladock_mysql", "\n".join(calls))
        self.assertNotIn("--volumes", "\n".join(calls))
        self.assertNotIn("rmi", "\n".join(calls))
        self.assertIn("my_project_laravel_app", "\n".join(calls))
        self.assertIn("my_project_laravel_root_web_app", "\n".join(calls))
        self.assertTrue((self.app_dir / "docker-compose.yml").is_file())
        self.assertTrue((self.app_dir / ".docker-compose-db.yml").is_file())
        self.assertIn("tetap dipertahankan", result.stdout)

    def test_rejects_removed_image_deletion_option(self):
        result = self.run_destroy(self.app_dir, "--with-images")

        self.assertNotEqual(result.returncode, 0)
        self.assertIn("--with-images tidak didukung", result.stderr)
        self.assertFalse(self.call_log.exists())


if __name__ == "__main__":
    unittest.main()
