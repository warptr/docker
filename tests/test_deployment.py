"""Offline regressions: real scripts and archives, mocked network and Docker."""

import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest
import zipfile


REPO = Path(__file__).resolve().parents[1]
ASSET = "mp-core-all-amd64.tar.gz"
VERSION = "150.0.7871.114.6"
COMMIT = "1" * 40
OTHER_COMMIT = "2" * 40
ARCHIVE_PATH = f"archive/{COMMIT}.zip"
ARCHIVE_ROOT = f"docker-{COMMIT}/"


def branch_response(*names):
    return {"body": json.dumps([{"name": name, "commit": {"sha": COMMIT if i == 0 else OTHER_COMMIT}}
                                for i, name in enumerate(names)])}

NETWORK_MOCK = r'''#!/usr/bin/python3
import json, os, pathlib, sys, time
args = sys.argv[1:]
url = args[-1]
flag = '-o' if '-o' in args else '-O'
output = pathlib.Path(args[args.index(flag) + 1])
probe = str(output) == '-'
with open(os.environ['NETWORK_LOG'], 'a') as log:
    log.write(json.dumps({'url':url, 'args':args, 'probe':probe}) + '\n')
routes = json.loads(pathlib.Path(os.environ['NETWORK_ROUTES']).read_text())
for key, route in routes.items():
    if key in url:
        if probe:
            time.sleep(route.get('probe_delay', 0))
            if 'file' in route:
                with open(route['file'], 'rb') as source:
                    sys.stdout.buffer.write(source.read(4))
            else:
                sys.stdout.write(route.get('body', '')[:4])
            sys.exit(route.get('status', 0))
        if 'file' in route:
            output.write_bytes(pathlib.Path(route['file']).read_bytes())
        else:
            output.write_text(route.get('body', ''))
        sys.exit(route.get('status', 0))
if not probe: output.write_text('')
sys.exit(22)
'''

DOCKER_MOCK = r'''#!/usr/bin/python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ['DOCKER_LOG'], 'a') as log:
    log.write(json.dumps(args) + '\n')
if args[0] == 'inspect':
    print(os.environ.get('MOCK_STATE', 'running healthy'))
    sys.exit(0)
if args[0] == 'compose': args = args[1:]
if args[0] == 'version': sys.exit(0)
if args[0] == 'config':
    if '--services' in args:
        if os.environ.get('MOCK_SERVICES_STATUS'):
            sys.exit(int(os.environ['MOCK_SERVICES_STATUS']))
        print('qbittorrent\nmoviepilot\namilys-emby')
    sys.exit(int(os.environ.get('MOCK_CONFIG_STATUS', '0')))
if args[0] == 'up': sys.exit(int(os.environ.get('MOCK_UP_STATUS', '0')))
if args[0] == 'ps':
    print(args[-1] + '-id')
    sys.exit(0)
sys.exit(2)
'''


class DeploymentTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="nas-tests-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.base = self.root / "docker space"
        self.media = self.root / "media #$'space"
        self.bin = self.root / "bin"
        self.bin.mkdir()
        # Restricted PATH also lets us exercise wget-only NAS installations.
        for command in ["awk", "basename", "bash", "cat", "cp", "date", "grep", "gzip", "head",
                        "mkdir", "mktemp", "mv", "rm", "rmdir", "sed", "sha256sum",
                        "sleep", "tar", "timeout", "tr", "uname", "unzip"]:
            source = shutil.which(command)
            if source:
                (self.bin / command).symlink_to(source)
        for command, contents in [("curl", NETWORK_MOCK), ("wget", NETWORK_MOCK),
                                  ("docker", DOCKER_MOCK)]:
            self.write_command(command, contents)
        self.routes = self.root / "routes.json"
        self.netlog = self.root / "network.log"
        self.dockerlog = self.root / "docker.log"
        self.env = dict(os.environ, PATH=str(self.bin), GITHUB_PROXY="",
                        NETWORK_ROUTES=str(self.routes), NETWORK_LOG=str(self.netlog),
                        DOCKER_LOG=str(self.dockerlog))
        self.env.pop("BASH_ENV", None)
        self.env.pop("DOCKER_PATH", None)
        self.env.pop("MEDIA_PATH", None)
        self.route_map = {"api.github.com": branch_response("main")}
        self.make_core()
        self.make_install_archive()

    def write_command(self, name, contents):
        path = self.bin / name
        if path.is_symlink():
            path.unlink()
        path.write_text(contents)
        path.chmod(0o755)

    def make_core(self, *, executable=True, bad_structure=False):
        archive = self.root / "core.tar.gz"
        with tarfile.open(archive, "w:gz") as tar:
            name = "wrong/chrome" if bad_structure else f"chromium-{VERSION}/chrome"
            info = tarfile.TarInfo(name)
            content = b"#!/bin/sh\nexit 0\n"
            info.size = len(content)
            info.mode = 0o755 if executable else 0o644
            tar.addfile(info, io.BytesIO(content))
            tar.addfile(tarfile.TarInfo(".last_update_check"))
            tar.addfile(tarfile.TarInfo(".welcome_shown"))
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        self.route_map[ASSET + ".sha256"] = {"body": f"{digest}  {ASSET}\n"}
        self.route_map[ASSET] = {"file": str(archive)}

    def make_install_archive(self, updater=None, env=None):
        media_zip = io.BytesIO()
        with zipfile.ZipFile(media_zip, "w") as z:
            z.writestr("existing.txt", "preset media")
            z.writestr("new.txt", "new media")
        archive = self.root / "install.zip"
        with zipfile.ZipFile(archive, "w") as z:
            z.writestr(ARCHIVE_ROOT + "docker/moviepilot-v2/docker-compose.yml", "services: {}\n")
            z.writestr(ARCHIVE_ROOT + "docker/moviepilot-v2/config/user.db", "preset database")
            z.writestr(ARCHIVE_ROOT + "docker/moviepilot-v2/config/new.conf", "new config")
            z.writestr(ARCHIVE_ROOT + "docker/qbittorrent/config/qBittorrent.conf", "preset qb")
            z.writestr(ARCHIVE_ROOT + "update_mp_core.sh", updater or (REPO / "update_mp_core.sh").read_text())
            z.writestr(ARCHIVE_ROOT + "media.zip", media_zip.getvalue())
            if env is not None:
                z.writestr(ARCHIVE_ROOT + "docker/moviepilot-v2/.env", env)
        self.route_map[ARCHIVE_PATH] = {"file": str(archive)}

    def run_script(self, script, stdin, *, timeout=15, args=(), **env):
        self.routes.write_text(json.dumps(self.route_map))
        return subprocess.run([str(self.bin / "bash"), str(REPO / script), *args],
                              input=stdin, text=True, capture_output=True,
                              cwd=self.root, env=dict(self.env, **env), timeout=timeout)

    def run_update(self, **env):
        return self.run_script("update_mp_core.sh", str(self.base) + "\n", **env)

    def run_install(self, **env):
        return self.run_script("mp-setup.sh", f"1\n{self.base}\n{self.media}\n", **env)

    def old_core(self):
        core = self.base / "moviepilot-v2/core"
        core.mkdir(parents=True)
        (core / "old-browser").write_text("working old browser")
        return core

    def assert_old_preserved(self, result):
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.base / "moviepilot-v2/core/old-browser").read_text(), "working old browser")
        self.assertFalse((self.base / "moviepilot-v2/.core-update.lock").exists())
        self.assertFalse(list((self.base / "moviepilot-v2").glob(".core-update.*")))

    def test_failed_download_preserves_old_core(self):
        self.old_core()
        self.route_map[ASSET] = {"body": "partial archive", "status": 8}
        self.assert_old_preserved(self.run_update())

    def test_corrupt_archive_preserves_old_core(self):
        self.old_core()
        self.route_map[ASSET] = {"body": "<html>proxy error</html>"}
        self.assert_old_preserved(self.run_update())

    def test_checksum_mismatch_preserves_old_core(self):
        self.old_core()
        self.route_map[ASSET + ".sha256"] = {"body": f"{'0' * 64}  {ASSET}\n"}
        self.assert_old_preserved(self.run_update())

    def test_missing_browser_preserves_old_core(self):
        self.old_core()
        self.make_core(bad_structure=True)
        self.assert_old_preserved(self.run_update())

    def test_invalid_checksum_file_is_not_silently_ignored(self):
        self.old_core()
        self.route_map[ASSET + ".sha256"] = {"body": "not a checksum\n"}
        self.assert_old_preserved(self.run_update())

    def test_nonexecutable_browser_preserves_old_core(self):
        self.old_core()
        self.make_core(executable=False)
        self.assert_old_preserved(self.run_update())

    def test_success_keeps_backup_and_executable(self):
        self.old_core()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        chrome = self.base / f"moviepilot-v2/core/chromium-{VERSION}/chrome"
        self.assertTrue(os.access(chrome, os.X_OK))
        backups = list((self.base / "moviepilot-v2").glob("core.backup.*"))
        self.assertEqual(len(backups), 1)
        self.assertTrue((backups[0] / "old-browser").is_file())

    def test_promotion_failure_restores_old_core(self):
        self.old_core()
        real_mv = shutil.which("mv")
        self.write_command("mv", f'''#!/bin/bash
for arg in "$@"; do case "$arg" in */new-core) exit 19 ;; esac; done
exec '{real_mv}' "$@"
''')
        self.assert_old_preserved(self.run_update())
        self.assertFalse(list((self.base / "moviepilot-v2").glob("core.backup.*")))

    def test_legacy_release_without_checksum_still_checks_archive(self):
        self.route_map[ASSET + ".sha256"] = {"status": 22}
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("兼容旧版 Release", result.stderr)

    def test_invalid_proxy_archive_falls_back_to_direct(self):
        self.route_map = {"proxy.invalid": {"body": "broken", "status": 8}, **self.route_map}
        result = self.run_update(GITHUB_PROXY="https://proxy.invalid")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [json.loads(line)["url"] for line in self.netlog.read_text().splitlines()]
        self.assertEqual(requests[-1], f"https://github.com/warptr/docker/releases/download/v2-latest/{ASSET}")
        self.assertTrue(all(url.startswith(("https://proxy.invalid/", "https://github.com/")) for url in requests))

    def test_standalone_downloaders_match_shared_source(self):
        helper = (REPO / ".github/scripts/github-download.sh").read_text().rstrip()
        expected = f"# BEGIN SHARED GITHUB DOWNLOADER\n{helper}\n# END SHARED GITHUB DOWNLOADER"
        for name in ("mp-setup-choose.sh", "mp-setup.sh", "update_mp_core.sh"):
            with self.subTest(script=name):
                self.assertIn(expected, (REPO / name).read_text())
        branch_helper = (REPO / ".github/scripts/github-branches.sh").read_text().rstrip()
        expected_branches = f"# BEGIN SHARED GITHUB BRANCHES\n{branch_helper}\n# END SHARED GITHUB BRANCHES"
        for name in ("mp-setup-choose.sh", "mp-setup.sh"):
            with self.subTest(script=name):
                self.assertIn(expected_branches, (REPO / name).read_text())

    def test_scripts_resist_proxy_rewriting_literal_github_urls(self):
        for name in ("mp-setup-choose.sh", "mp-setup.sh", "update_mp_core.sh"):
            with self.subTest(script=name):
                script = (REPO / name).read_text()
                rewritten = re.sub(r"https://(?:raw\.githubusercontent\.com|api\.github\.com|github\.com)",
                                   r"https://gh.jjj.gv.uy/\g<0>", script)
                self.assertEqual(rewritten, script)

    def test_updater_removes_existing_proxy_before_selecting_a_source(self):
        self.env.pop("GITHUB_PROXY")
        original = (REPO / "update_mp_core.sh").read_text()
        for prefix in ("https://gh.jjj.gv.uy/https://", "https://ghfast.top/gh.jjj.gv.uy/https://"):
            with self.subTest(prefix=prefix):
                script = original.replace('DOWNLOAD_URL="${GITHUB_HTTPS}github.com/', f'DOWNLOAD_URL="{prefix}github.com/')
                self.assertNotEqual(script, original)
                updater = self.root / "rewritten.sh"
                updater.write_text(script)
                self.netlog.unlink(missing_ok=True)
                result = self.run_script(updater, f"{self.base}\n")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                urls = [json.loads(line)["url"] for line in self.netlog.read_text().splitlines()]
                base = f"https://gh.jjj.gv.uy/https://github.com/warptr/docker/releases/download/v2-latest/{ASSET}"
                self.assertEqual(urls, [base + ".sha256", base])

    def test_default_proxy_list_falls_back_for_entire_installation(self):
        self.env.pop("GITHUB_PROXY")
        self.route_map = {
            "gh-proxy.com/": {"status": 22},
            "fastly.jsdelivr.net/": {"body": "<html>proxy error</html>"},
            "gh.acmsz.top/": {"body": "<html>proxy error</html>"},
            "gh.jjj.gv.uy/https://raw.githubusercontent.com/": {"status": 22},
            f"cdn.jsdelivr.net/gh/warptr/docker@{COMMIT}/mp-setup.sh": {
                "file": str(REPO / "mp-setup.sh")},
            **self.route_map,
        }
        result = self.run_script("mp-setup-choose.sh", f"1\n{self.base}\n{self.media}\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [json.loads(line)["url"] for line in self.netlog.read_text().splitlines()]
        self.assertTrue(any(url.startswith("https://gh.jjj.gv.uy/https://api.github.com/repos/warptr/docker/branches?") for url in requests))
        self.assertIn(f"https://fastly.jsdelivr.net/gh/warptr/docker@{COMMIT}/mp-setup.sh", requests)
        self.assertIn(f"https://cdn.jsdelivr.net/gh/warptr/docker@{COMMIT}/mp-setup.sh", requests)
        self.assertIn(f"https://gh.jjj.gv.uy/https://github.com/warptr/docker/{ARCHIVE_PATH}", requests)
        self.assertIn(f"https://gh.jjj.gv.uy/https://github.com/warptr/docker/releases/download/v2-latest/{ASSET}", requests)
        self.assertTrue(all(f"@{COMMIT}/mp-setup.sh" in url for url in requests if "jsdelivr.net" in url))

    def test_default_preferred_proxy_is_used_without_testing_other_proxies(self):
        self.env.pop("GITHUB_PROXY")
        self.route_map["raw.githubusercontent.com"] = {"file": str(REPO / "mp-setup.sh")}
        result = self.run_script("mp-setup-choose.sh", f"1\n{self.base}\n{self.media}\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [json.loads(line) for line in self.netlog.read_text().splitlines()]
        self.assertEqual(len(requests), 5)
        self.assertTrue(all(entry["url"].startswith("https://gh.jjj.gv.uy/") for entry in requests))
        self.assertFalse(any(entry["probe"] for entry in requests))

    def test_custom_proxy_list_is_shared_with_child_scripts(self):
        self.env.pop("GITHUB_PROXY")
        self.route_map = {
            "unavailable.invalid/": {"status": 22},
            "raw.githubusercontent.com": {"file": str(REPO / "mp-setup.sh")},
            **self.route_map,
        }
        result = self.run_script("mp-setup-choose.sh", f"1\n{self.base}\n{self.media}\n",
                                 GITHUB_PROXIES="https://unavailable.invalid https://working.invalid")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [entry["url"] for entry in map(json.loads, self.netlog.read_text().splitlines()) if not entry["probe"]]
        self.assertTrue(all(url.startswith(("https://unavailable.invalid/", "https://working.invalid/")) for url in requests))
        self.assertEqual(sum(url.startswith("https://working.invalid/") for url in requests), 5)

    def test_large_download_probes_remaining_proxies_only_after_preferred_fails(self):
        self.env.pop("GITHUB_PROXY")
        core = self.route_map[ASSET]["file"]
        archive = self.route_map[ARCHIVE_PATH]["file"]
        self.route_map = {
            "gh.jjj.gv.uy/": {"status": 28},
            "slow.invalid/https://github.com/warptr/docker/archive/": {"file": archive, "probe_delay": .5},
            "slow.invalid/https://github.com/warptr/docker/releases/download/v2-latest/" + ASSET + ".sha256": self.route_map[ASSET + ".sha256"],
            "slow.invalid/https://github.com/warptr/docker/releases/download/v2-latest/" + ASSET: {"file": core, "probe_delay": .5},
            "broken.invalid/": {"body": "<html>error</html>"},
            **self.route_map,
        }
        result = self.run_install(GITHUB_PROXIES="https://gh.jjj.gv.uy https://slow.invalid https://broken.invalid https://fast.invalid")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [json.loads(line) for line in self.netlog.read_text().splitlines()]
        for suffix in (f"/{COMMIT}.zip", "/" + ASSET):
            matches = [entry for entry in requests if entry["url"].endswith(suffix)]
            self.assertEqual(sum(entry["probe"] for entry in matches), 3)
            self.assertFalse(matches[0]["probe"])
            self.assertTrue(matches[0]["url"].startswith("https://gh.jjj.gv.uy/"))
            self.assertEqual([entry["url"].split('/')[2] for entry in matches if not entry["probe"]], ["gh.jjj.gv.uy", "fast.invalid"])

    def test_standalone_installer_tries_last_proxy_for_api_and_archive(self):
        self.env.pop("GITHUB_PROXY")
        self.route_map = {
            "gh-proxy.com/": {"status": 22},
            "gh.acmsz.top/": {"body": "[]"},
            "gh.jjj.gv.uy/": {"status": 22},
            **self.route_map,
        }
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [json.loads(line)["url"] for line in self.netlog.read_text().splitlines()]
        self.assertTrue(any(url.startswith("https://github.chenc.dev/https://api.github.com/repos/warptr/docker/branches?") for url in requests))
        self.assertIn(f"https://github.chenc.dev/https://github.com/warptr/docker/{ARCHIVE_PATH}", requests)
        self.assertFalse(any("jsdelivr.net" in url for url in requests))

    def test_explicit_empty_proxy_bypasses_configured_list(self):
        result = self.run_update(GITHUB_PROXY="", GITHUB_PROXIES="https://unused.invalid")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [json.loads(line)["url"] for line in self.netlog.read_text().splitlines()]
        self.assertEqual(len(requests), 2)
        self.assertTrue(all(url.startswith("https://github.com/") for url in requests))

    def test_wget_only_installation(self):
        (self.bin / "curl").unlink()
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_existing_update_lock_is_respected(self):
        self.old_core()
        lock = self.base / "moviepilot-v2/.core-update.lock"
        lock.mkdir()
        result = self.run_update()
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(lock.is_dir())
        self.assertFalse(self.netlog.exists())

    def test_rejects_empty_root_and_relative_paths(self):
        for value in ["/", "/tmp/..", "relative/path"]:
            with self.subTest(value=value):
                result = self.run_script("update_mp_core.sh", value + "\n")
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(self.netlog.exists())

    def test_reinstall_preserves_user_data_and_backs_up_deployment(self):
        deploy = self.base / "moviepilot-v2"
        (deploy / "config").mkdir(parents=True)
        (deploy / "config/user.db").write_text("user database")
        (deploy / "docker-compose.yml").write_text("old compose")
        (deploy / ".env").write_text("CUSTOM=keep\nDOCKER_PATH=/old\nMEDIA_PATH=/old\n")
        self.media.mkdir()
        (self.media / "existing.txt").write_text("user media")
        result = self.run_install(DOCKER_PATH="/wrong-inherited", MEDIA_PATH="/wrong-inherited")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((deploy / "config/user.db").read_text(), "user database")
        self.assertEqual((self.media / "existing.txt").read_text(), "user media")
        self.assertTrue((self.media / "new.txt").is_file())
        self.assertTrue((deploy / "config/new.conf").is_file())
        env = (deploy / ".env").read_text()
        self.assertIn("CUSTOM=keep", env)
        self.assertIn("DOCKER_PATH='" + str(self.base) + "'", env)
        self.assertIn(str(self.media).replace("'", "\\'"), env)
        backup = list((self.base / ".nas-deploy-backups").glob("*"))
        self.assertEqual(len(backup), 1)
        self.assertEqual((backup[0] / "docker-compose.yml").read_text(), "old compose")
        self.assertIn("CUSTOM=keep", (backup[0] / ".env").read_text())
        self.assertIn('--force-recreate', self.dockerlog.read_text())

    def test_selected_branch_env_supplies_defaults(self):
        self.route_map["api.github.com"] = branch_response("dsm")
        self.make_install_archive(env=f'DOCKER_PATH={self.base}\nMEDIA_PATH="{self.media}"\nCUSTOM=branch-setting\n')
        result = self.run_script("mp-setup.sh", "1\n\n\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.base / "moviepilot-v2/core").is_dir())
        self.assertTrue((self.media / "new.txt").is_file())
        self.assertIn("CUSTOM=branch-setting", (self.base / "moviepilot-v2/.env").read_text())
        self.assertIn(f"/{COMMIT}.zip", self.netlog.read_text())

    def test_manual_paths_override_branch_defaults(self):
        other = self.root / "unused branch default"
        self.make_install_archive(env=f"DOCKER_PATH={other}/docker\nMEDIA_PATH={other}/media\n")
        result = self.run_install()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.base / "moviepilot-v2/core").is_dir())
        self.assertFalse(other.exists())

    def test_missing_branch_defaults_require_input(self):
        result = self.run_script("mp-setup.sh", "1\n\n\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("缺失的路径请手动输入", result.stdout)
        self.assertFalse(self.base.exists())
        self.assertFalse(self.dockerlog.exists())

    def test_zspace_placeholders_are_rejected_before_creating_directories(self):
        self.route_map["api.github.com"] = branch_response("zspace-arm")
        placeholder = self.root / "sata11/158********/data"
        self.make_install_archive(env=f"DOCKER_PATH={placeholder}/docker\nMEDIA_PATH={placeholder}/media\n")
        result = self.run_script("mp-setup.sh", "1\n\n\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("查询路径", result.stdout)
        self.assertIn("星号占位符", result.stderr)
        self.assertFalse((self.root / "sata11").exists())

    def test_env_paths_support_quotes_comments_crlf_without_execution(self):
        marker = self.root / "should-not-exist"
        # Phone/account placeholders are data, and unrelated .env keys never execute.
        self.media = self.root / "quoted media #space"
        self.make_install_archive(env=f"IGNORED=$(touch '{marker}')\r\n DOCKER_PATH = '{self.base}' # docker\r\nMEDIA_PATH=\"{self.media}\" # media\r\n")
        result = self.run_script("mp-setup.sh", "1\n\n\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(marker.exists())
        self.assertTrue((self.media / "new.txt").is_file())

    def test_failed_core_initialization_propagates(self):
        self.make_install_archive("#!/bin/bash\nexit 17\n")
        result = self.run_install()
        self.assertEqual(result.returncode, 17, result.stdout + result.stderr)
        self.assertNotIn('"up"', self.dockerlog.read_text())
        self.assertNotIn("✅ 部署完成", result.stdout)

    def test_failed_compose_start_propagates(self):
        result = self.run_install(MOCK_UP_STATUS="23")
        self.assertEqual(result.returncode, 23, result.stdout + result.stderr)
        self.assertNotIn("✅ 部署完成", result.stdout)

    def test_invalid_compose_aborts_before_core_download(self):
        result = self.run_install(MOCK_CONFIG_STATUS="24")
        self.assertEqual(result.returncode, 24, result.stdout + result.stderr)
        self.assertNotIn("releases/download", self.netlog.read_text())

    def test_unhealthy_container_is_not_reported_as_success(self):
        result = self.run_install(MOCK_STATE="running unhealthy")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("✅ 部署完成", result.stdout)

    def test_service_query_failure_propagates(self):
        result = self.run_install(MOCK_SERVICES_STATUS="25")
        self.assertEqual(result.returncode, 25, result.stdout + result.stderr)

    def test_failed_nonempty_zip_is_not_extracted(self):
        self.route_map[ARCHIVE_PATH] = {"body": "partial", "status": 8}
        result = self.run_install()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.base / "moviepilot-v2").exists())

    def test_chooser_propagates_child_exit(self):
        self.route_map["raw.githubusercontent.com"] = {"body": "#!/bin/bash\nread -p 'choice: ' choice\nexit 17\n"}
        result = self.run_script("mp-setup-choose.sh", "1\n")
        self.assertEqual(result.returncode, 17, result.stdout + result.stderr)

    def test_chooser_rejects_html_response(self):
        self.route_map["raw.githubusercontent.com"] = {"body": "<html>not found</html>\n"}
        result = self.run_script("mp-setup-choose.sh", "1\n")
        self.assertNotEqual(result.returncode, 0)

    def test_chooser_runs_current_menu_without_second_read(self):
        self.route_map["api.github.com"] = branch_response("dsm", "main")
        self.route_map["raw.githubusercontent.com"] = {"body": (REPO / "mp-setup.sh").read_text()}
        self.make_install_archive(env=f'DOCKER_PATH={self.base}\nMEDIA_PATH="{self.media}"\n')
        result = self.run_script("mp-setup-choose.sh", "01\n\n\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.count("请选择你要部署的分支："), 1)
        self.assertIn("-> 已选择分支: dsm", result.stdout)
        requests = [json.loads(line)["url"] for line in self.netlog.read_text().splitlines()]
        self.assertEqual(sum("api.github.com" in url for url in requests), 1)
        self.assertTrue(any(f"/{COMMIT}.zip" in url for url in requests))
        self.assertTrue((self.base / "moviepilot-v2/core").is_dir())

    def test_chooser_downloads_script_and_archive_by_selected_commit(self):
        self.route_map["api.github.com"] = {"body": json.dumps([
            {"name": "main", "commit": {"sha": OTHER_COMMIT}},
            {"name": "zspace", "commit": {"sha": COMMIT}},
        ])}
        self.route_map[f"/{COMMIT}/mp-setup.sh"] = {"file": str(REPO / "mp-setup.sh")}
        self.route_map["/zspace/mp-setup.sh"] = {"body": "#!/bin/bash\nexit 17\n"}
        result = self.run_script("mp-setup-choose.sh", f"2\n{self.base}\n{self.media}\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [json.loads(line)["url"] for line in self.netlog.read_text().splitlines()]
        self.assertIn(f"https://raw.githubusercontent.com/warptr/docker/{COMMIT}/mp-setup.sh", requests)
        self.assertIn(f"https://github.com/warptr/docker/{ARCHIVE_PATH}", requests)
        self.assertFalse(any("/archive/refs/heads/" in url for url in requests))

    def test_pinned_archive_rejects_cached_branch_zip_and_falls_back(self):
        self.env.pop("GITHUB_PROXY")
        self.route_map["api.github.com"] = branch_response("zspace")
        stale = self.root / "stale.zip"
        with zipfile.ZipFile(stale, "w") as z:
            z.writestr("docker-zspace/docker/moviepilot-v2/docker-compose.yml", "services: {}\n")
            z.writestr("docker-zspace/update_mp_core.sh", "#!/bin/bash\nexit 19\n")
        self.route_map = {f"gh.jjj.gv.uy/https://github.com/warptr/docker/{ARCHIVE_PATH}": {"file": str(stale)},
                          **self.route_map}
        result = self.run_install(GITHUB_PROXIES="https://gh.jjj.gv.uy https://working.invalid")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [json.loads(line)["url"] for line in self.netlog.read_text().splitlines()]
        self.assertIn(f"https://working.invalid/https://github.com/warptr/docker/{ARCHIVE_PATH}", requests)
        self.assertTrue((self.base / "moviepilot-v2/core").is_dir())

    def test_preset_branch_can_use_explicit_commit_without_api(self):
        result = self.run_script("mp-setup.sh", f"{self.base}\n{self.media}\n", args=("zspace", COMMIT))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = [json.loads(line)["url"] for line in self.netlog.read_text().splitlines()]
        self.assertFalse(any("api.github.com" in url for url in requests))
        self.assertIn(f"https://github.com/warptr/docker/{ARCHIVE_PATH}", requests)

    def test_preset_branch_resolves_commit_without_second_menu(self):
        self.route_map["api.github.com"] = branch_response("zspace")
        result = self.run_script("mp-setup.sh", f"{self.base}\n{self.media}\n", args=("zspace",))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("请选择你要部署的分支", result.stdout)
        self.assertIn(f"/{COMMIT}.zip", self.netlog.read_text())

    def test_invalid_preset_branch_is_rejected_before_download(self):
        result = self.run_script("mp-setup.sh", "", args=("../main",))
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.netlog.exists())
        self.assertFalse(self.base.exists())


if __name__ == "__main__":
    unittest.main()
