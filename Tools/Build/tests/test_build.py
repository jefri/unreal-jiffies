# /// script
# requires-python = ">=3.11"
# dependencies = ["pytest", "pytest-xdist", "clang==21.1.7"]
# ///
"""Tests for the release scripts, with stand-ins for gh and gcloud. They never use the network.

Run: uv run Tools/Build/tests/test_build.py
"""

import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
from pathlib import Path

import pytest

BUILD = Path(__file__).resolve().parents[1]
SHA = "a" * 40
SUM = "b" * 64
NAMES = {
    "windows": "SkyTrip-1.4-windows-x64.zip",
    "linux": "SkyTrip-1.4-linux-x64.tar.xz",
    "mac": "SkyTrip-1.4-mac-arm64.dmg",
}


@pytest.fixture
def run(tmp_path):
    """Run a script with fake commands first on PATH. Every fake appends its arguments to calls.log."""
    fakes = tmp_path / "bin"
    fakes.mkdir()

    def fake(name, body):
        path = fakes / name
        path.write_text(f'#!/usr/bin/env python3\nimport json, os, sys\nfrom pathlib import Path\n'
                        f'T = Path({str(tmp_path)!r})\nA = sys.argv[1:]\n'
                        f'with open(T / "calls.log", "a") as log: log.write({name!r} + " " + " ".join(A) + "\\n")\n{body}')
        path.chmod(0o755)

    def go(*command, **env):
        return subprocess.run(
            [str(part) for part in command], capture_output=True, text=True, timeout=50,
            env={**os.environ, "GITHUB_ACTIONS": "", "GITHUB_REPOSITORY": "Example/airship", "PATH": f"{fakes}:{os.environ['PATH']}", **env})

    go.fake = fake
    go.dir = tmp_path
    go.calls = lambda: (tmp_path / "calls.log").read_text() if (tmp_path / "calls.log").exists() else ""
    scripts(go)
    (tmp_path / "Airship.uproject").write_text("{}")
    (tmp_path / "Config").mkdir()
    (tmp_path / "Config/DefaultGame.ini").write_text(f"ProjectVersion={VERSION}\n")
    return go


# What the game is called now, which a real release's tag must match
VERSION = "1.4.0"


def lib(run, code):
    return run("bash", "-c", f'set -euo pipefail; . "{scripts(run)}/lib.sh"; {code}')


# --- Names --------------------------------------------------------------------


@pytest.mark.parametrize("tag, version", [("release/1.4", "1.4"), ("release/test-2_a", "test-2_a")])
def test_version_from_tag(run, tag, version):
    assert lib(run, f"version_from_tag {tag}").stdout.strip() == version


@pytest.mark.parametrize("tag", ["1.4", "release/", "release/a/b", "release/$(id)", "release/a b", "release/..", "release/.x"])
def test_bad_tags_are_refused(run, tag):
    result = lib(run, f"version_from_tag '{tag}'")
    assert result.returncode != 0 and not result.stdout


# --- Only the release workflow may use the Mac ----------------------------------

GOOD_JOB = {
    "JIFFIES_GITHUB_REPO": "Example/airship",
    "GITHUB_REPOSITORY": "Example/airship",
    "GITHUB_EVENT_NAME": "push",
    "GITHUB_REF": "refs/tags/release/1.4",
    "GITHUB_WORKFLOW_REF": "Example/airship/.github/workflows/release.yml@refs/tags/release/1.4",
}


def test_game_controls_package_and_tool_pins(run):
    assert lib(run, 'asset_name 1.4 Mac').stdout.strip() == NAMES["mac"]
    scripts(run, PACKAGE_NAME="SecondGame")
    result = lib(run, 'asset_name 1.0 Linux; echo "$MAX_ASSET_BYTES $RUNNER_VERSION $SYMBOL_UPLOAD_VERSION"')
    assert result.returncode == 0, result.stderr
    assert result.stdout.startswith("SecondGame-1.0-linux-x64.tar.xz\n2147483647 ")


def test_wrong_repository_aborts_before_any_api_call(run):
    result = run(scripts(run) / "release.sh", "prepare", "release/1.4.0",
                 GITHUB_ACTIONS="true", GITHUB_REPOSITORY="someone/airship")
    assert result.returncode != 0 and "wrong GitHub repository" in result.stderr
    assert not run.calls()


def test_unconfigured_fleet_aborts_before_creating_a_draft(run):
    result = run(scripts(run, GCP_PROJECT_NUMBER="") / "release.sh", "prepare", "release/1.4.0",
                 GITHUB_ACTIONS="true")
    assert result.returncode != 0 and "configure GCP_PROJECT" in result.stderr
    assert not run.calls()


def test_guard_allows_the_release_workflow(run):
    assert run(BUILD / "mac/job_guard.sh", **GOOD_JOB).returncode == 0


@pytest.mark.parametrize("change", [
    {"GITHUB_EVENT_NAME": "pull_request"},
    {"GITHUB_EVENT_NAME": "workflow_dispatch"},
    {"GITHUB_REPOSITORY": "someone/airship"},
    {"GITHUB_REF": "refs/heads/main"},
    {"GITHUB_WORKFLOW_REF": "Example/airship/.github/workflows/other.yml@refs/tags/release/1.4"},
    {"GITHUB_WORKFLOW_REF": "Example/airship/.github/workflows/release.yml@refs/pull/3/merge"},
    {"GITHUB_WORKFLOW_REF": ""},
])
def test_guard_refuses_anything_else(run, change):
    result = run(BUILD / "mac/job_guard.sh", **{**GOOD_JOB, **change})
    assert result.returncode != 0 and "Refused" in result.stdout


# --- Publishing -----------------------------------------------------------------

GH_RELEASE = """
R = json.loads((T / "release.json").read_text())
if A[:2] == ["release", "view"]:
    if R["state"] == "none": sys.exit("release not found")
    if R["state"] == "error": sys.exit("HTTP 502")
    print(R["state"] if "isDraft" in A else json.dumps(R["assets"]))
elif A[:2] == ["release", "download"]:
    out = Path(A[A.index("--dir") + 1])
    for i, a in enumerate(A):
        if a == "--pattern" and A[i + 1] in R["files"]: (out / A[i + 1]).write_text(R["files"][A[i + 1]])
"""


def release(run, state="draft", version="1.4", **record_changes):
    """A complete release. record_changes maps a platform to fields to change in its build record."""
    assets, files = [], {}
    for platform, name in NAMES.items():
        name = name.replace("1.4", version)
        record = {"package": name, "crash_reporting": "1", "commit": SHA, "engine": "5.9.0", "sha256": SUM, "signed": platform == "mac"}
        record.update(record_changes.get(platform, {}))
        assets.append({"name": name, "state": "uploaded", "digest": f"sha256:{SUM}"})
        files[f"{name}.sha256"] = f"{SUM}  {name}\n"
        files[f"{name}.json"] = json.dumps(record)
    return {"state": state, "assets": assets, "files": files}


def scripts(run, **pins):
    """Install the library into a temporary game with its own settings."""
    copy = run.dir / "Plugins/UnrealJiffies/Tools/Build"
    if not copy.exists():
        shutil.copytree(BUILD, copy, ignore=shutil.ignore_patterns(".terraform"))
        (run.dir / "Build").mkdir()
        (run.dir / "Build/UnrealJiffies.env").write_text(
            "UE_PROJECT=Airship\nPACKAGE_NAME=SkyTrip\nGAME_TITLE='Sky Trip'\nGITHUB_REPO=Example/airship\n"
            "CRASH_REPORTS=1\nBUGSPLAT_DATABASE=testdb\nGCP_PROJECT=airship\nGCP_PROJECT_NUMBER=12345\n")
    if pins:
        with open(run.dir / "Build/UnrealJiffies.env", "a") as env:
            env.writelines(f"{key}={value}\n" for key, value in pins.items())
    return copy


def publish(run, data, tag="release/1.4", mac_sign=1, final_sha=SHA):
    (run.dir / "release.json").write_text(json.dumps(data))
    run.fake("gh", GH_RELEASE)
    run.fake("git", f"""
assert A[0] == "ls-remote"
sha = {final_sha!r} if "release upload" in (T / "calls.log").read_text() else {SHA!r}
if sha:
    print("d" * 40, A[-2], sep="\\t")
    print(sha, A[-1], sep="\\t")
""")
    return run(scripts(run, MAC_SIGN=mac_sign) / "release.sh", "publish", tag, SHA)


def test_publishes_when_all_three_verify(run):
    result = publish(run, release(run))
    assert result.returncode == 0, result.stderr
    assert "release edit release/1.4 --draft=false" in run.calls()


@pytest.mark.parametrize("target", ["", "e" * 40])
def test_publish_rechecks_the_tag_after_uploading_checksums(run, target):
    result = publish(run, release(run), final_sha=target)
    assert result.returncode != 0 and "now points at" in result.stderr
    assert "release edit" not in run.calls()


def test_test_tags_stay_drafts(run):
    result = publish(run, release(run, version="test-1"), "release/test-1")
    assert result.returncode == 0, result.stderr
    assert "release edit" not in run.calls()


def damaged_digest(data): data["assets"][0]["digest"] = "sha256:" + "c" * 64
def no_digest(data): data["assets"][0]["digest"] = None
def missing_package(data): data["assets"].pop()
def missing_record(data): data["files"].popitem()


@pytest.mark.parametrize("damage", [damaged_digest, no_digest, missing_package, missing_record])
def test_damaged_release_stays_a_draft(run, damage):
    data = release(run)
    damage(data)
    result = publish(run, data)
    assert result.returncode != 0 and "stays a draft" in result.stderr
    assert "release edit" not in run.calls()


@pytest.mark.parametrize("changes", [
    {"linux": {"commit": "d" * 40}}, {"mac": {"crash_reporting": "trial"}}, {"windows": {"package": "Other.zip"}}, {"windows": {"engine": "5.8.1"}}, {"mac": {"signed": False}}])
def test_wrong_build_stays_a_draft(run, changes):
    assert publish(run, release(run, **changes)).returncode != 0
    assert "release edit" not in run.calls()


def upload(run, *names):
    folder = run.dir / "package"
    folder.mkdir()
    for name in names:
        (folder / name).touch()
    (run.dir / "release.json").write_text(json.dumps(release(run)))
    run.fake("gh", GH_RELEASE)
    run.fake("jq", "sys.exit('the Windows build VM has no jq')")
    return run(scripts(run) / "release.sh", "upload", "release/1.4", folder)


@pytest.mark.parametrize("platform", ["linux", "mac"])
def test_upload_includes_symbols(run, platform):
    package = NAMES[platform]
    names = [package, f"{package}.sha256", f"{package}.json", f"{package}.symbols.tar.gz"]
    result = upload(run, *names)
    assert result.returncode == 0, result.stderr
    sent = next(line for line in run.calls().splitlines() if line.startswith("gh release upload")).split()[5:]
    assert [Path(path).name for path in sent] == names
    assert not any(line.startswith("jq ") for line in run.calls().splitlines())


def test_disabled_crash_reporting_never_sends_symbols(run):
    copy = scripts(run, CRASH_REPORTS=0, BUGSPLAT_DATABASE="")
    name = NAMES["mac"]
    assert upload(run, name, name + ".sha256", name + ".json", name + ".symbols.tar.gz").returncode == 0
    assert "symbols.tar.gz" not in run.calls()
    before = run.calls()
    assert run(copy / "release.sh", "symbols", "release/1.4", SHA).returncode == 0
    assert run.calls() == before


def test_upload_rejects_another_product(run):
    name = "Other-1.4-mac-arm64.dmg"
    assert upload(run, name, name + ".sha256", name + ".json", name + ".symbols.tar.gz").returncode != 0
    assert "release upload" not in run.calls()


def test_upload_needs_symbols(run):
    package = NAMES["mac"]
    result = upload(run, package, f"{package}.sha256", f"{package}.json")
    assert result.returncode != 0 and "release upload" not in run.calls()


UPLOADER = '#!/bin/sh\necho "$@" "$SYMBOL_UPLOAD_CLIENT_SECRET" >>"$SENT"\nls "$8" >>"$SENT"\necho "$UPLOADER_SAYS"\n'


def send_symbols(run, uploader=UPLOADER, missing=None, **env):
    run.fake("curl", f"Path(A[A.index('-o') + 1]).write_text({uploader!r})")
    run.fake("gh", "import io, tarfile\nname = A[A.index('--pattern') + 1]\n"
                   f"if name == {missing!r}: sys.exit('no assets match')\n"
                   "with tarfile.open(Path(A[A.index('--dir') + 1]) / name, 'w:gz') as tar:\n"
                   "    tar.addfile(tarfile.TarInfo(name.split('-')[2]), io.BytesIO())\n"
                   "    if 'linux' in name: tar.addfile(tarfile.TarInfo('Game.psym'), io.BytesIO())\n")
    copy = scripts(run, BUGSPLAT_DATABASE="testdb", SYMBOL_UPLOAD_SHA256=hashlib.sha256(UPLOADER.encode()).hexdigest())
    env = {"SYMBOL_UPLOAD_CLIENT_ID": "id", "SYMBOL_UPLOAD_CLIENT_SECRET": "secret", "SENT": str(run.dir / "sent"), **env}
    result = run(copy / "release.sh", "symbols", "release/1.4", SHA, **env)
    return result, (run.dir / "sent").read_text() if (run.dir / "sent").exists() else ""


def test_symbols_of_every_platform_are_sent(run):
    result, sent = send_symbols(run)
    assert result.returncode == 0, result.stderr
    assert sent.count(f"-b testdb -a SkyTrip -v {SHA[:10]} -d") == 3
    assert all(f"\n{platform}\n" in sent for platform in NAMES)
    assert "\nGame.sym\n" in sent and "Game.psym" not in sent
    assert "secret" not in run.calls() + result.stdout + result.stderr


@pytest.mark.parametrize("problem", [
    {"uploader": "#!/bin/sh\n"}, {"SYMBOL_UPLOAD_CLIENT_SECRET": ""},
    {"UPLOADER_SAYS": "Worker 1 skipping Game.sym (extension: .sym), missing dbgId..."}, {"missing": f"{NAMES['linux']}.symbols.tar.gz"}])
def test_missing_symbols_fail_the_release(run, problem):
    assert send_symbols(run, **problem)[0].returncode != 0


QUOTAS = {"GPUS-ALL-REGIONS-per-project": 0, "NVIDIA-T4-VWS-GPUS-per-project-region": 1, "CPUS-ALL-REGIONS-per-project": 60,
          "CPUS-PER-VM-FAMILY-per-project-region": 60, "HDB-TOTAL-GB-per-project-region": 800, "HDB-TOTAL-THROUGHPUT-per-project-region": 1000}


@pytest.mark.parametrize("options, asked", [
    ([], None), (["--gpus", "1"], []), (["--gpus", "1", "--request"], ["GPUS-ALL-REGIONS-per-project"]),
    (["--gpus", "2", "--request"], ["GPUS-ALL-REGIONS-per-project", "NVIDIA-T4-VWS-GPUS-per-project-region"])])
def test_gpu_quota_is_separate(run, options, asked):
    run.fake("gcloud", "print('someone')")
    infos = [{"quotaId": name, "dimensionsInfos": [{"details": {"value": str(value)} if value else {}}]} for name, value in QUOTAS.items()]
    infos[3]["dimensionsInfos"][0]["dimensions"] = {"vm_family": "C3D"}
    run.fake("curl", f"sys.stdin.read()\nprint(json.dumps({{'quotaInfos': {infos!r}}}))")
    result = run(scripts(run) / "gcp/check_quota.sh", *options)
    assert (result.returncode == 0) == (asked is None), result.stdout + result.stderr
    sent = [json.loads(line.split("--data ")[1].split(" https://")[0]) for line in run.calls().splitlines() if "--data" in line]
    assert [body["quotaId"] for body in sent] == (asked or [])
    assert all(body["quotaConfig"]["preferredValue"] == options[1] for body in sent)


def test_unsigned_mac_is_fine_while_signing_is_off(run):
    result = publish(run, release(run, mac={"signed": False}), mac_sign=0)
    assert result.returncode == 0, result.stderr


# --- Preparing --------------------------------------------------------------------


def prepare(run, state, remote=SHA, version=VERSION, **env):
    (run.dir / "release.json").write_text(json.dumps({"state": state, "assets": [], "files": {}}))
    run.fake("gh", GH_RELEASE)
    run.fake("git", f'print({SHA!r} if A[0] == "rev-parse" else {remote!r} + "\\trefs/tags/release/{version}")')
    return run(scripts(run) / "release.sh", "prepare", f"release/{version}", **env)


def test_prepare_passes_the_games_cloud_settings_to_auth(run):
    result = prepare(run, "draft", GITHUB_ACTIONS="true")
    assert result.returncode == 0, result.stderr
    assert result.stdout.endswith("project=airship\nproject_number=12345\n")


@pytest.mark.parametrize("state, creates", [("none", True), ("draft", False)])
def test_prepare_creates_or_reuses_the_draft(run, state, creates):
    result = prepare(run, state)
    assert result.stdout == f"version={VERSION}\nsha={SHA}\n", result.stderr
    assert (f"release create release/{VERSION} --draft" in run.calls()) == creates


@pytest.mark.parametrize("state, remote", [("published", SHA), ("error", SHA), ("none", "e" * 40)])
def test_prepare_refuses(run, state, remote):
    result = prepare(run, state, remote)
    assert result.returncode != 0 and not result.stdout
    assert "release create" not in run.calls()


def test_release_tag_must_match_the_project_version(run):
    result = prepare(run, "none", version="0.9.9")
    assert result.returncode != 0 and "does not match ProjectVersion" in result.stderr
    assert prepare(run, "none", version="test-1").returncode == 0


# --- The build VMs ------------------------------------------------------------------

# jobs.json maps an attempt to {platform: [state, state, ...]}; the last state repeats.
GH_JOBS = """
if A[0] == "api" and "/jobs?" in A[1]:
    attempt = A[1].split("/attempts/")[1].split("/")[0]
    platform = A[3].split("build-")[1].split('"')[0]
    assert 'split(" / ")' in A[3]
    states = json.loads((T / "jobs.json").read_text()).get(attempt, {}).get(platform, [])
    seen = T / f"seen-{attempt}-{platform}"
    n = int(seen.read_text()) if seen.exists() else 0
    seen.write_text(str(n + 1))
    if states: print(states[min(n, len(states) - 1)])
elif A[0] == "api":
    assert json.load(sys.stdin)["runner_group_id"] == 1
    print("jit")
"""
GCLOUD = """
vms = T / "vms"; vms.mkdir(exist_ok=True)
if "create" in A:
    if (T / "no-capacity").exists() and "--zone=us-central1-a" in A: sys.exit("ZONE_RESOURCE_POOL_EXHAUSTED")
    if (T / "broken").exists(): sys.exit("image not found")
    (vms / A[A.index("create") + 1]).write_text("z")
elif "delete" in A: (vms / A[A.index("delete") + 1]).unlink()
elif "list" in A:
    f = next(a for a in A if a.startswith("--filter="))
    if "name=" in f:
        if (vms / f.split("name=")[1]).exists(): print("z")
    else:
        for vm in vms.iterdir(): print(vm.name + "\\tz")
"""
OK, FAILED, QUEUED, RUNNING = "completed success", "completed failure", "queued null", "in_progress null"


def fleet(run, jobs, command="supervise", attempt="1", **env):
    copy = scripts(run)
    (copy / "gcp/github_app.sh").write_text("#!/bin/sh\necho token\n")  # The real one needs an App.
    (run.dir / "jobs.json").write_text(json.dumps(jobs))
    run.fake("gh", GH_JOBS)
    run.fake("gcloud", GCLOUD)
    return run(copy / "gcp/fleet.sh", command, GITHUB_RUN_ID="77", GITHUB_RUN_ATTEMPT=attempt,
               GITHUB_ACTIONS="", JIFFIES_POLL_SECONDS="0", **env)


def started(run):
    return [line.split(" create ")[1].split()[0] for line in run.calls().splitlines() if " create " in line]


def leftover(run):
    return list((run.dir / "vms").iterdir())


def test_starts_and_deletes_both_vms(run):
    result = fleet(run, {"1": {"windows": [QUEUED, RUNNING, OK], "linux": [QUEUED, OK]}})
    assert result.returncode == 0, result.stderr
    assert started(run) == ["release-windows-77-1", "release-linux-77-1"]
    assert not leftover(run)
    assert "--no-service-account" in run.calls() and "--instance-termination-action=DELETE" in run.calls()


def test_fails_with_a_failed_build_after_the_other_ends(run):
    result = fleet(run, {"1": {"windows": [QUEUED, FAILED], "linux": [QUEUED, RUNNING, RUNNING, OK]}})
    assert result.returncode != 0
    assert not leftover(run) and "run cancel" not in run.calls()


@pytest.mark.parametrize("second_attempt", [{"windows": [QUEUED, OK], "linux": [OK]}, {"windows": [QUEUED, OK]}])
def test_retry_starts_only_the_failed_platform(run, second_attempt):
    result = fleet(run, {"1": {"windows": [FAILED], "linux": [OK]}, "2": second_attempt}, attempt="2")
    assert result.returncode == 0, result.stderr
    assert started(run) == ["release-windows-77-2"]


def test_tries_the_next_zone_without_capacity(run):
    (run.dir / "no-capacity").touch()
    result = fleet(run, {"1": {"windows": [QUEUED, OK], "linux": [OK]}})
    assert result.returncode == 0, result.stderr
    assert "--zone=us-central1-b" in run.calls()


def test_cancels_the_run_when_no_vm_can_start(run):
    (run.dir / "broken").touch()
    result = fleet(run, {"1": {"windows": [QUEUED], "linux": [QUEUED]}})
    assert result.returncode != 0 and "run cancel 77" in run.calls()


def test_replaces_a_vm_that_never_takes_its_job_once(run):
    result = fleet(run, {"1": {"windows": [QUEUED], "linux": [OK]}}, JIFFIES_BOOT_LIMIT_SECONDS="0")
    assert result.returncode != 0
    assert started(run) == ["release-windows-77-1"] * 2
    assert "run cancel 77" in run.calls() and not leftover(run)


def test_stop_deletes_everything_left(run):
    (run.dir / "vms").mkdir()
    for vm in ("release-windows-77-1", "release-linux-77-1"):
        (run.dir / "vms" / vm).write_text("z")
    assert fleet(run, {}, "stop").returncode == 0
    assert not leftover(run)


# --- Building the VM images ---------------------------------------------------------

GCLOUD_BAKE = """
if "images" in A and "describe" in A:
    if not (T / "saved").exists(): sys.exit("not found")
    print("READY")
elif "images" in A and "create" in A:
    if not (T / "refused").exists(): (T / "saved").touch()
    if (T / "refused").exists() or (T / "dropped").exists(): sys.exit("connection lost")
elif "get-guest-attributes" in A:
    # The VM's old result stays readable until the resumed script reports its own.
    polls = (T / "calls.log").read_text().count("get-guest-attributes")
    if (T / "stale").exists() and polls < 3: print("1 failed in engine build")
    else: print((T / "attempt").read_text(), (T / "status").read_text())
elif "get-serial-port-output" in A: print((T / "console").read_text())
elif "instances" in A and "create" in A:
    if (T / "conflict").exists(): sys.exit("already exists")
    print(123)
elif "--format=value(id,status,labels.purpose)" in A:
    print(123, (T / "state").read_text(), "other" if (T / "unrelated").exists() else "image-bake")
elif "--format=value(id)" in A: print(456 if (T / "replaced").exists() else 123)
elif "describe" in A: print((T / "state").read_text())
for a in A:
    if "attempt=" in a: (T / "attempt").write_text(a.split("attempt=")[1])
"""


def bake(run, status, console="", *options, state="RUNNING"):
    (run.dir / "status").write_text(status)
    (run.dir / "console").write_text(console)
    (run.dir / "state").write_text(state)
    run.fake("gcloud", GCLOUD_BAKE)
    run.fake("sleep", "")
    return run(scripts(run) / "images/bake.sh", "linux", "1", *options, TMPDIR=str(run.dir))


@pytest.mark.parametrize("status, console, error", [
    ("ok", "Finished running startup scripts", None),
    ("failed in engine setup (exit 141)", "", "failed in engine setup"),
    ("running: engine setup", "Finished running startup scripts", "ended without a result"),
])
def test_bake_ends_when_the_vm_does(run, status, console, error):
    result = bake(run, status, console)
    assert (result.returncode == 0) == (error is None), result.stderr
    assert (run.dir / "saved").exists() == (error is None)
    assert (error or "") in result.stderr
    assert "instances delete bake-linux-v1" in run.calls()


@pytest.mark.parametrize("problem", ["conflict", "replaced"])
def test_bake_never_deletes_another_jobs_vm(run, problem):
    (run.dir / problem).touch()
    assert bake(run, "ok").returncode != 0
    assert "instances delete" not in run.calls() and "instances stop" not in run.calls()
    assert "images create" not in run.calls()


def test_resume_refuses_an_unrelated_vm(run):
    (run.dir / "unrelated").touch()
    assert bake(run, "", "", "--resume").returncode != 0
    for command in ("add-metadata", "reset", "stop", "delete"):
        assert f"instances {command}" not in run.calls()


def test_failed_bake_can_be_kept_and_resumed(run):
    result = bake(run, "failed in engine build (exit 1)", "", "--keep")
    assert result.returncode != 0 and "--resume" in result.stdout
    assert "instances delete" not in run.calls()

    (run.dir / "calls.log").unlink()
    (run.dir / "stale").touch()
    result = bake(run, "ok", "Finished running startup scripts", "--resume")
    assert result.returncode == 0, result.stderr
    assert "instances reset" in run.calls() and "instances create" not in run.calls()
    assert "instances delete" in run.calls()


def test_resume_only_saves_a_stopped_vm(run):
    assert bake(run, "", "", "--resume", state="TERMINATED").returncode == 0
    assert "instances reset" not in run.calls() and (run.dir / "saved").exists()


@pytest.mark.parametrize("problem, saved", [("dropped", True), ("refused", False)])
def test_lost_connection_does_not_fail_a_saved_image(run, problem, saved):
    (run.dir / problem).touch()
    result = bake(run, "ok", "Finished running startup scripts")
    assert (result.returncode == 0) == saved, result.stderr
    assert saved or "could not save" in result.stderr


# --- The check before a push ----------------------------------------------------------------

@pytest.fixture
def repo(run):
    """A repository with these scripts, whose compiler rejects EDITOR_ONLY and whose lint rejects HIDDEN."""
    scripts(run, BUGSPLAT_DATABASE="testdb")
    (run.dir / "Plugins/UnrealJiffies/Tools/Build/mac/find_xcode.sh").write_text("#!/bin/sh\nxcode-select -p\n")
    build = run.dir / ".unreal-jiffies/Example/airship/UE_5.9.0/Engine/Build/BatchFiles/Mac/Build.sh"
    build.parent.mkdir(parents=True)
    build.write_text('#!/bin/sh\necho compile >>"$HOME/calls.log"\nfor a; do case "$a" in -Project=*) p="${a#-Project=}" ;; esac; done\n'
                     '! grep -H "EDITOR_ONLY" "$(dirname "$p")/Source/game.cpp" | sed "s/$/ error: no such thing/" | grep .\n')
    build.chmod(0o755)
    run.fake("uv", 'sys.exit("HIDDEN" in Path(A[-1], "Source/game.cpp").read_text())')
    run.fake("git-lfs", 'print(sys.stdin.read(), file=open(T / "lfs.log", "a"))')
    (run.dir / "Source").mkdir()

    def go(*command, **env):
        return run(*command, HOME=str(run.dir), GIT_CONFIG_NOSYSTEM="1", GIT_AUTHOR_NAME="a", GIT_AUTHOR_EMAIL="a@example.com",
                   GIT_COMMITTER_NAME="a", GIT_COMMITTER_EMAIL="a@example.com", **env)

    def git(*arguments, **env):
        return go("git", "-C", run.dir, *arguments, **env)

    def commit(code):
        (run.dir / "Source/game.cpp").write_text(code)
        git("add", "Source", "Config", "Airship.uproject", "Plugins", "Build")
        assert git("commit", "-qm", code).returncode == 0

    git("init", "-qb", "main")
    git("init", "-q", "--bare", "remote.git")
    git("remote", "add", "origin", str(run.dir / "remote.git"))
    commit("fine")
    assert go(run.dir / "Plugins/UnrealJiffies/Tools/Build/hooks/install.sh").returncode == 0
    go.git, go.commit = git, commit
    go.verify = lambda *arguments: go(run.dir / "Plugins/UnrealJiffies/Tools/Build/mac/verify.sh", *arguments)
    go.compiles = lambda: run.calls().count("compile")
    return go


mac_only = pytest.mark.skipif(sys.platform != "darwin", reason="the check runs on the Mac")


@mac_only
def test_local_includes_edits_without_reusing_editor_files(repo, run):
    scripts_dir = run.dir / "Plugins/UnrealJiffies/Tools/Build"
    (run.dir / "Source/game.cpp").write_text("uncommitted")
    (run.dir / "Source/new.cpp").write_text("added")
    # Git reports a submodule as a directory. Include its edited working files.
    child = run.dir / "Plugins/Utility"
    child.mkdir()
    assert repo("git", "-C", child, "init", "-qb", "main").returncode == 0
    (child / "source.cpp").write_text("module code")
    assert repo("git", "-C", child, "add", "source.cpp").returncode == 0
    assert repo("git", "-C", child, "commit", "-qm", "module").returncode == 0
    assert repo.git("add", "Plugins/Utility").returncode == 0
    (child / "source.cpp").write_text("edited module code")
    (run.dir / ".gitignore").write_text("/Intermediate/\n")
    (run.dir / "Intermediate").mkdir()
    (run.dir / "Intermediate/editor.pch").touch()
    run.fake("caffeinate", """
root = Path(A[1]).parents[4]
assert root != T and not (root / "Intermediate").exists()
assert (root / "Source/game.cpp").read_text() == "uncommitted"
assert (root / "Source/new.cpp").read_text() == "added"
assert (root / "Plugins/Utility/source.cpp").read_text() == "edited module code"
assert not (root / "Plugins/Utility/.git").exists()
assert A[2:] == ["Mac", "demo", str(T / "Saved/Releases/demo")]
""")
    result = repo(scripts_dir / "mac/local.sh", "demo")
    assert result.returncode == 0 and "caffeinate" in run.calls(), result.stderr
    assert not list((run.dir / ".unreal-jiffies/Example/airship").glob("local.*"))
    assert (run.dir / "Intermediate/editor.pch").exists()


@mac_only
def test_verify_checks_the_commit_and_not_the_working_folder(repo, run):
    (run.dir / "Source/game.cpp").write_text("EDITOR_ONLY")
    result = repo.verify()
    assert result.returncode == 0, result.stdout + result.stderr
    assert repo.verify().returncode == 0 and repo.compiles() == 1  # already passed


@mac_only
@pytest.mark.parametrize("code", ["EDITOR_ONLY", "HIDDEN"])
def test_verify_fails_until_the_code_is_fixed(repo, code):
    repo.commit(code)
    assert repo.verify().returncode != 0
    assert repo.verify().returncode != 0
    assert repo.verify("HEAD~1").returncode == 0
    repo.commit("fixed")
    assert repo.verify().returncode == 0


def build_tool(run, crashes, error):
    """A build command that fails the given number of times."""
    run.fake("build", f"""
if (T / "calls.log").read_text().count("build ") <= {crashes}:
    print({error!r}, file=sys.stderr)
    sys.exit(134)
print("built", *A)
""")
    return run(BUILD / "mac/ubt.sh", "build", "a b")


LOST_LOG = "Could not find file Trace.uba\n   at EpicGames.Core.Log.BackupLogFile(FileReference outputFile)"


def test_build_that_lost_the_log_is_repeated(run):
    result = build_tool(run, 2, LOST_LOG)
    assert (result.returncode, result.stdout) == (0, "built a b\n") and run.calls().count("build ") == 3


@pytest.mark.parametrize("error, runs", [("error: no such thing", 1), (LOST_LOG, 5)])
def test_other_build_failures_are_reported(run, error, runs):
    result = build_tool(run, 99, error)
    assert result.returncode == 134 and error.splitlines()[0] in result.stdout
    assert run.calls().count("build ") == runs


@mac_only
@pytest.mark.parametrize("ref", ["main", "HEAD:refs/tags/release/1.4"])
def test_push_of_bad_code_is_stopped(repo, run, ref):
    repo.commit("EDITOR_ONLY")
    result = repo.git("push", "-q", "origin", ref)
    assert result.returncode != 0 and "error: no such thing" in result.stderr
    assert not repo.git("ls-remote", "origin").stdout
    assert repo.git("push", "-q", "origin", ref, JIFFIES_SKIP_VERIFY="1").returncode == 0


@mac_only
def test_push_of_good_code_still_uploads_lfs_files(repo, run):
    result = repo.git("push", "-q", "origin", "main")
    assert result.returncode == 0, result.stderr
    assert "refs/heads/main" in (run.dir / "lfs.log").read_text()


@mac_only
def test_other_branches_and_deletions_are_not_checked(repo):
    repo.commit("EDITOR_ONLY")
    assert repo.git("push", "-q", "origin", "HEAD:refs/heads/idea").returncode == 0
    assert repo.git("push", "-q", "origin", "HEAD:refs/tags/release/1.4", JIFFIES_SKIP_VERIFY="1").returncode == 0
    assert repo.git("push", "-q", "origin", ":refs/tags/release/1.4").returncode == 0
    assert repo.compiles() == 0


@mac_only
def test_install_keeps_somebody_elses_hook(repo, run):
    hook = run.dir / ".git/hooks/pre-push"
    hook.write_text("#!/bin/sh\nmine\n")
    assert repo(run.dir / "Plugins/UnrealJiffies/Tools/Build/hooks/install.sh").returncode != 0
    assert "mine" in hook.read_text()


# --- A Mac package accepted before the release ----------------------------------------------

@pytest.fixture
def mac(repo, run):
    """The Mac with a candidate package for HEAD. release() is the Mac job, whose engine cannot build."""
    engine = run.dir / ".unreal-jiffies/Example/airship/UE_5.9.0/Engine"
    (engine / "Build/Build.version").write_text('{\n"MajorVersion": 5,\n"MinorVersion": 9,\n"PatchVersion": 0\n}')
    uat = engine / "Build/BatchFiles/RunUAT.sh"
    uat.write_text("#!/bin/sh\necho building; cat Config/Mac/MacEngine.ini Config/Mac/MacGame.ini; exit 9\n")
    uat.chmod(0o755)
    run.fake("git-lfs", "")
    run.fake("sw_vers", "print('27.3')")
    commit = repo.git("rev-parse", "HEAD").stdout.strip()
    repo.folder = run.dir / ".unreal-jiffies/Example/airship/candidates" / commit
    repo.folder.mkdir(parents=True)
    repo.package = repo.folder / "SkyTrip-candidate-mac-arm64.dmg"
    repo.package.write_text("game")
    Path(f"{repo.package}.symbols.tar.gz").write_text("symbols")
    repo.record = {"package": repo.package.name, "crash_reporting": "1", "commit": commit, "engine": "5.9.0", "toolchain": "Xcode 27.3, macOS 27.3", "game_version": "1.4.0.1",
                   "signed": False, "sha256": hashlib.sha256(b"game").hexdigest()}
    repo.write = lambda **changes: Path(f"{repo.package}.json").write_text(json.dumps(repo.record | changes))
    repo.write()
    repo.accept = lambda: repo(run.dir / "Plugins/UnrealJiffies/Tools/Build/mac/candidate.sh", "accept")
    assert repo.git("clone", "-q", str(run.dir), str(run.dir / "job")).returncode == 0
    repo.release = lambda: repo(run.dir / "job/Plugins/UnrealJiffies/Tools/Build/package.sh", "Mac", "1.4", run.dir / "out", GITHUB_ACTIONS="true")
    return repo


@mac_only
def test_release_uses_the_accepted_package(mac, run):
    assert mac.accept().returncode == 0
    result = mac.release()
    assert result.returncode == 0, result.stdout + result.stderr
    name = NAMES["mac"]
    assert (run.dir / "out" / name).read_text() == "game"
    assert (run.dir / "out" / f"{name}.symbols.tar.gz").read_text() == "symbols"
    assert (run.dir / "out" / f"{name}.sha256").read_text() == f"{mac.record['sha256']}  {name}\n"
    record = json.loads((run.dir / "out" / f"{name}.json").read_text())
    assert record == mac.record | {"package": name, "accepted_as": mac.package.name}


@mac_only
@pytest.mark.parametrize("change", [
    lambda mac: (mac.folder / "accepted").unlink(),
    lambda mac: mac.package.write_text("other game"),
    lambda mac: mac.write(toolchain="Xcode 27.2, macOS 27.3"),
    lambda mac: mac.write(engine="5.8.0"),
    lambda mac: mac.write(signed=True),
    lambda mac: mac.write(crash_reporting="trial"),
    lambda mac: mac.write(commit=SHA),
    lambda mac: mac.write(game_version="1.4.0.1-hazards"),
    lambda mac: Path(f"{mac.package}.symbols.tar.gz").unlink(),
], ids=["not accepted", "changed", "toolchain", "engine", "signing", "trial endpoint", "commit", "game version", "no symbols"])
def test_release_builds_when_the_package_does_not_fit(mac, run, change):
    assert mac.accept().returncode == 0
    change(mac)
    result = mac.release()
    assert result.returncode == 9 and "building" in result.stdout, result.stdout + result.stderr
    assert not list((run.dir / "out").glob("*.dmg*"))


@mac_only
def test_build_reports_crashes_under_its_commit(mac, run):
    result = mac.release()
    assert f'DataRouterUrl="https://testdb.bugsplat.com/post/ue4/SkyTrip/{mac.record["commit"][:10]}"' in result.stdout
    assert "ProjectVersion=1.4.0.1\n" in result.stdout
    assert [path.name for path in (run.dir / "job/Config").rglob("*")] == ["DefaultGame.ini"]


@mac_only
def test_release_needs_a_place_for_crash_reports(mac, run):
    assert mac.accept().returncode == 0
    with open(run.dir / "job/Build/UnrealJiffies.env", "a") as env:
        env.write("BUGSPLAT_DATABASE=\n")
    result = mac.release()
    assert result.returncode == 1 and "BUGSPLAT_DATABASE is empty" in result.stderr


@mac_only
def test_another_commit_does_not_get_the_package(mac):
    assert mac.accept().returncode == 0
    mac.commit("newer")
    assert "has no package" in mac.accept().stderr


@mac_only
def test_a_package_that_changed_cannot_be_accepted(mac):
    mac.package.write_text("other game")
    assert mac.accept().returncode != 0 and not (mac.folder / "accepted").exists()


# --- Package a tiny Linux game with a fake engine on a Mac or Linux host ----------------------

@pytest.mark.parametrize("product", ["Airship", "SkyTrip"])
def test_linux_package_names_and_record(repo, run, product):
    folder = scripts(run, PACKAGE_NAME=product, MIN_COOKED_BYTES=3, CRASH_REPORTS=0)
    engine = run.dir / "engine"
    (engine / "Build/BatchFiles").mkdir(parents=True)
    (engine / "Build/Build.version").write_text(json.dumps(
        {"MajorVersion": 5, "MinorVersion": 9, "PatchVersion": 0}, indent=2))
    uat = engine / "Build/BatchFiles/RunUAT.sh"
    uat.write_text("""#!/bin/bash
set -eu
[[ "$*" == *"-target=Airship "* && "$*" == *"/Airship.uproject"* ]]
grep -F 'DataRouterUrl=""' Config/Linux/LinuxEngine.ini
for arg; do case "$arg" in -archivedirectory=*) staged="${arg#*=}/Linux" ;; esac; done
mkdir -p "$staged" Binaries/Linux
touch "$staged/CrashReportClient" "$staged/Airship.sh" Binaries/Linux/Airship-Linux-Shipping.psym
printf game >"$staged/game.pak"
""")
    uat.chmod(0o755)
    # macOS tar lacks GNU tar's reproducibility flags.
    run.fake("tar", """args = [a for a in A if not a.startswith(("--sort", "--owner", "--group", "--numeric-owner", "--mtime"))]
os.execv("/usr/bin/tar", ["tar", *args])""")
    run.fake("git-lfs", "")
    out = run.dir / "output"
    result = repo(folder / "package.sh", "Linux", "demo", out, UE_ENGINE=str(engine), LINUX_MULTIARCH_ROOT=str(engine))
    assert result.returncode == 0, result.stdout + result.stderr
    assert not (run.dir / "Config/Linux").exists()
    game = out / f"{product}-demo-linux-x64.tar.xz"
    contents = subprocess.check_output(["tar", "-tf", game], text=True).splitlines()
    assert f"{product}/{product}.sh" in contents
    info = json.loads(Path(f"{game}.json").read_text())
    assert info["package"] == game.name
    assert info["sha256"] == hashlib.sha256(game.read_bytes()).hexdigest()
    assert info["bytes"] == game.stat().st_size
    assert info["crash_reporting"] == "0"


# --- What players cannot use ----------------------------------------------------------------

def bundle(tmp_path, *archs):
    """An app with a sandboxed program and a library outside the usual folders, as Unreal places them."""
    app = tmp_path / "Game.app"
    program, library = app / "Contents/MacOS/Game", app / "Contents/UE/libpart.dylib"
    program.parent.mkdir(parents=True)
    library.parent.mkdir()
    (app / "Contents/Info.plist").write_text('<plist version="1.0"><dict><key>CFBundleExecutable</key><string>Game</string>'
                                             '<key>CFBundleIdentifier</key><string>com.example.game</string></dict></plist>')
    (tmp_path / "sandbox").write_text('<plist version="1.0"><dict><key>com.apple.security.network.client</key><true/></dict></plist>')
    source = tmp_path / "game.c"
    source.write_text("static __attribute__((noinline)) int secret_name(int a) { return a * 3; }\nint part(int a) { return secret_name(a); }\n"
                      "int main(int argc, char **argv) { return part(argc) - 3; }\n")
    flags = [flag for arch in archs for flag in ("-arch", arch)]
    subprocess.run(["clang", *flags, source, "-o", program], check=True)
    subprocess.run(["clang", *flags, "-dynamiclib", source, "-o", library], check=True)
    library.chmod(0o644)
    subprocess.run(["codesign", "-f", "-s", "-", library], check=True)
    subprocess.run(["codesign", "-f", "-s", "-", "--entitlements", tmp_path / "sandbox", app], check=True)
    return app, program, library


@mac_only
def test_slim_leaves_a_signed_app_for_apple_silicon(tmp_path):
    app, program, library = bundle(tmp_path, "arm64", "x86_64")
    result = subprocess.run([BUILD / "mac/slim.sh", app], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    say = lambda *command: subprocess.run(command, capture_output=True, text=True, check=True).stdout
    assert say("lipo", "-archs", program).split() == say("lipo", "-archs", library).split() == ["arm64"]
    assert "secret_name" not in say("nm", program)
    assert "network.client" in say("codesign", "-d", "--entitlements", "-", "--xml", program)
    # As package.sh does next
    say("codesign", "-f", "-s", "-", "--preserve-metadata=identifier,entitlements,flags", app)
    say("codesign", "--verify", "--deep", "--strict", app)
    say("codesign", "--verify", "--strict", library)
    assert "network.client" in say("codesign", "-d", "--entitlements", "-", "--xml", app)


@mac_only
def test_slim_refuses_code_for_intel_only(tmp_path):
    app, _, _ = bundle(tmp_path, "x86_64")
    result = subprocess.run([BUILD / "mac/slim.sh", app], capture_output=True, text=True)
    assert result.returncode != 0 and "no Apple silicon code" in result.stderr


# --- Visual C++ files -------------------------------------------------------------------------

@pytest.mark.parametrize("version", ["3.13", ""])
def test_windows_python_layout(run, version):
    engine = run.dir / "Epic Games/Engine"
    python = engine / "Binaries/ThirdParty/Python3" / version / "Win64/python.exe"
    python.parent.mkdir(parents=True)
    assert lib(run, f'windows_python "{engine}"').returncode != 0
    python.touch()
    assert lib(run, f'windows_python "{engine}"').stdout.strip() == str(python)


def cabinet(files):
    """An uncompressed cabinet, the simplest that the format allows."""
    data = b"".join(files.values())
    entries, at = b"", 0
    for name, content in files.items():
        entries += struct.pack("<IIHHHH", len(content), at, 0, 0, 0, 0x20) + name.encode() + b"\0"
        at += len(content)
    start = 36 + 8 + len(entries)
    head = struct.pack("<4sIIIIIBBHHHHH", b"MSCF", 0, start + 8 + len(data), 0, 44, 0, 3, 1, 1, len(files), 0, 0, 0)
    return head + struct.pack("<IHH", start, 1, 0) + entries + struct.pack("<IHH", 0, len(data), len(data)) + data


RUNTIME = ["msvcp140.dll", "msvcp140_1.dll", "msvcp140_2.dll", "vcruntime140.dll", "vcruntime140_1.dll"]


def vc_runtime(tmp_path, names):
    """The installer's shape: one cabinet of parts, some of them cabinets with a processor in each name."""
    x64 = cabinet({f"{name}_amd64": f"x64 {name}".encode() for name in names} | {"mfc140.dll_amd64": b"other"})
    arm = cabinet({f"{name}_arm64": b"arm" for name in RUNTIME})
    installer = tmp_path / "vc_redist.x64.exe"
    installer.write_bytes(b"MZ program MSCF text" + cabinet({"u0": b"picture"}) + cabinet({"a0": b"msi", "a1": arm, "a2": x64}) + b"signature")
    targets = [tmp_path / "game", tmp_path / "reporter"]
    for target in targets:
        target.mkdir()
    return targets, subprocess.run([sys.executable, BUILD / "vc_runtime.py", installer, *targets], capture_output=True, text=True)


@mac_only
def test_visual_cpp_files_go_beside_each_program(tmp_path):
    targets, result = vc_runtime(tmp_path, RUNTIME)
    assert result.returncode == 0, result.stderr
    for target in targets:
        assert {path.name: path.read_text() for path in target.iterdir()} == {name: f"x64 {name}" for name in RUNTIME}


@mac_only
def test_a_missing_visual_cpp_file_fails_the_build(tmp_path):
    targets, result = vc_runtime(tmp_path, RUNTIME[1:])
    assert result.returncode != 0 and "does not hold msvcp140.dll" in result.stderr
    assert not any(list(target.iterdir()) for target in targets)


# --- The game's version ---------------------------------------------------------------------

@mac_only
def test_game_version_counts_commits_since_the_last_release(repo, run):
    def version(folder=run.dir):
        result = repo("bash", "-c", f'. "{folder}/Plugins/UnrealJiffies/Tools/Build/lib.sh"; game_version')
        return result.stdout.strip() or result.stderr

    assert version() == "1.4.0.1"
    repo.git("tag", "demo-1.4")
    assert version() == "1.4.0.0"
    repo.commit("two")
    repo.git("tag", "release/test-9")
    repo.commit("three")
    assert version() == "1.4.0.2"
    repo.git("tag", "release/1.4.0")
    assert version() == "1.4.0.0"
    repo.commit("four")
    assert version() == "1.4.0.1"
    repo.git("switch", "-qc", "feature/hazards")
    assert version() == "1.4.0.1-hazards"
    repo.commit("five")
    assert version() == "1.4.0.2-hazards"

    # As a release build sees it: a commit without a branch, from a clone
    assert repo("git", "clone", "-q", run.dir, run.dir / "clone").returncode == 0
    for commit, expected in [("feature/hazards", "1.4.0.2-hazards"), ("main", "1.4.0.1")]:
        assert repo("git", "-C", run.dir / "clone", "checkout", "-q", "--detach", f"origin/{commit}").returncode == 0
        assert version(run.dir / "clone") == expected
    assert repo("git", "clone", "-q", "--depth=1", f"file://{run.dir}", run.dir / "shallow").returncode == 0
    assert "lacks the history" in version(run.dir / "shallow")


@mac_only
def test_version_bump_starts_at_zero_before_tagging_the_candidate(repo, run):
    def version():
        return repo("bash", "-c", f'. "{run.dir}/Plugins/UnrealJiffies/Tools/Build/lib.sh"; game_version').stdout.strip()

    config = run.dir / "Config/DefaultGame.ini"
    config.write_text("ProjectName=Airship\n")
    repo.commit("demo")
    repo.git("tag", "demo-1.4")
    config.write_text("ProjectVersion=1.4.0\n")
    repo.commit("record the existing version")
    repo.git("switch", "-qc", "next")
    repo.commit("gameplay changes")
    assert version() == "1.4.0.2-next"
    repo.git("switch", "-q", "main")
    repo.git("merge", "--ff-only", "next")
    config.write_text("ProjectVersion=1.4.1\n")
    repo.commit("bump the patch for release")
    assert version() == "1.4.1.0"
    repo.git("checkout", "-q", "--detach")
    assert version() == "1.4.1.0"
    repo.git("tag", "release/1.4.1")
    assert version() == "1.4.1.0"
    repo.git("switch", "-q", "main")
    repo.commit("next change")
    assert version() == "1.4.1.1"


# --- Names that only the Windows compiler rejects ------------------------------------------

SHADOWING = """
struct Base { int Role = 0; protected: int Layers = 0; private: int Owner = 0; static int Count; };
constexpr int Lines[] = {1};
namespace Inner { constexpr int Deep = 1; }
namespace Opened { using namespace Inner; constexpr int Panel = 1; }
namespace Closed { constexpr int Shut = 1; }
using namespace Opened;
struct Actor : Base
{
    int Own = 0;
    void Param(int Layers) {}  // hidden
    void Private() { int Owner = 1; }  // hidden
    void Lambda() { auto F = [this](int Role) { return Role; }; }  // hidden
    void Global() { int Lines = 2; }  // hidden
    void Nested(int A) { for (int I = 0; I < A; ++I) { int A = 2; } }  // hidden
    void Later(int Own);
    static void Static(int Own) {}
    void Fine(int InOwn) { { int B = 1; } { int B = 2; } }
};
void Actor::Later(int Own) {}  // hidden
void Free(int Role) {}
void Spaces(int Panel) {}  // hidden
void Deeper() { int Deep = 2; }  // hidden
void Closely(int Shut) {}
"""


@pytest.mark.skipif(sys.platform != "darwin", reason="reads code with Xcode's parser")
def test_lint_finds_what_the_windows_compiler_rejects(tmp_path):
    sys.path.insert(0, str(BUILD))
    lint = __import__("check_shadowing")
    code = tmp_path / "Source/code.cpp"
    code.parent.mkdir()
    code.write_text(SHADOWING)
    expected = {n for n, line in enumerate(SHADOWING.split("\n"), 1) if line.endswith("// hidden")}
    _, error, problems, names, declared = lint.scan(
        (str(code), ["-std=c++20", "-w"], str(tmp_path), f"{tmp_path}/Source/", lint.parser_library()))
    assert not error
    found = {at.line for at in problems} | {at.line for at in names if at.name in declared}
    assert found == expected


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q", "-n", "8", "-p", "no:cacheprovider", *sys.argv[1:]]))
