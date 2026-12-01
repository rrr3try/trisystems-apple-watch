"""Exercise the installer backend in the same bundle layout used by Finder."""

from __future__ import annotations

import os
import platform
import plistlib
import shlex
import shutil
import stat
import subprocess
from pathlib import Path

import pytest


PROJECT = Path(__file__).resolve().parents[1]
LABEL = "local.trisystems.workout-relay"
PAGE = Path("docs/trisystems_apple_watch.html")
USERSCRIPT = Path("scripts/trisystems_apple_watch.user.js")
BACKEND = Path("scripts/install_trisystems_icloud.sh")


@pytest.fixture(scope="module")
def workers(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, Path]:
    macos = platform.mac_ver()[0]
    if not macos or int(macos.split(".")[0]) < 15:
        pytest.skip("The bundled installer requires macOS 15 or newer")
    clang = subprocess.run(
        ["/usr/bin/xcrun", "--find", "clang"], capture_output=True, text=True, timeout=10
    )
    if clang.returncode != 0:
        pytest.skip("Apple clang is needed to build the signed test workers")

    sdk = subprocess.check_output(
        ["/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True, timeout=10
    ).strip()

    build = tmp_path_factory.mktemp("installer-workers")
    source = build / "worker.c"
    source.write_text(
        '#include <stdio.h>\n#include <string.h>\n'
        'int main(int argc, char **argv) {\n'
        '    if (argc != 2 || strcmp(argv[1], "--help") != 0) return 1;\n'
        '    printf("Synthetic relay version %d\\n", WORKER_VERSION);\n'
        '    return 0;\n'
        '}\n',
        encoding="utf-8",
    )
    first, second = build / "first", build / "second"
    for version, worker in enumerate((first, second), start=1):
        subprocess.run(
            [clang.stdout.strip(), "-isysroot", sdk, f"-DWORKER_VERSION={version}", source, "-o", worker],
            check=True,
            timeout=30,
        )
        subprocess.run(
            ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", worker],
            check=True,
            timeout=10,
        )
    return first, second


@pytest.fixture
def installation(tmp_path: Path, workers: tuple[Path, Path]) -> dict[str, Path]:
    contents = tmp_path / "Mount/TriSystems Installer.app/Contents"
    resources = contents / "Resources"
    worker = contents / "Helpers/TriSystemsWorkoutRelay"
    worker.parent.mkdir(parents=True)
    shutil.copy2(workers[0], worker)

    root = tmp_path / "User"
    downloads = root / "Downloads"
    cloud = root / "Library/Mobile Documents/com~apple~CloudDocs/TriSystems"
    for directory in (downloads, cloud):
        directory.mkdir(parents=True)

    launchctl = tmp_path / "launchctl"
    launchctl.write_text(
        """#!/bin/bash
set -eu
case "$1" in
    print) test -f "$FIXTURE_ROOT/loaded" ;;
    bootout)
        echo bootout >> "$FIXTURE_ROOT/launchctl.log"
        rm "$FIXTURE_ROOT/loaded"
        ;;
    bootstrap)
        test -f "$3"
        if [[ -f "$FIXTURE_ROOT/fail-next-bootstrap" ]]; then
            rm "$FIXTURE_ROOT/fail-next-bootstrap"
            echo 'bootstrap failed' >> "$FIXTURE_ROOT/launchctl.log"
            exit 17
        fi
        cp "$3" "$FIXTURE_ROOT/loaded"
        echo bootstrap >> "$FIXTURE_ROOT/launchctl.log"
        ;;
    *) exit 99 ;;
esac
""",
        encoding="utf-8",
    )
    launchctl.chmod(0o700)

    backend = (PROJECT / BACKEND).read_text(encoding="utf-8")
    backend = backend.replace("$HOME", "$FIXTURE_ROOT")
    backend = backend.replace("/bin/launchctl", shlex.quote(str(launchctl)))
    backend = backend.replace("/usr/bin/xcrun", shlex.quote(str(tmp_path / "missing-xcrun")))
    for resource in (PAGE, USERSCRIPT):
        target = resources / resource
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(PROJECT / resource, target)
    script = resources / BACKEND
    script.write_text(backend, encoding="utf-8")

    support = root / "Library/Application Support/TriSystemsWorkoutRelay"
    return {
        "mount": tmp_path / "Mount",
        "worker": worker,
        "script": script,
        "root": root,
        "downloads": downloads,
        "cloud": cloud,
        "executable": support / "TriSystemsWorkoutRelay",
        "plist": root / "Library/LaunchAgents" / f"{LABEL}.plist",
        "page": support / PAGE,
        "userscript": support / USERSCRIPT,
    }


def run_installation(
    installation: dict[str, Path], action: str, *, expected_status: int = 0
) -> None:
    result = subprocess.run(
        ["/bin/bash", installation["script"], action],
        cwd=installation["script"].parents[1],
        env={**os.environ, "FIXTURE_ROOT": str(installation["root"])},
        capture_output=True,
        text=True,
        timeout=20,
    )
    assert result.returncode == expected_status, result.stdout + result.stderr


def test_bundled_install_survives_unmount_and_uninstalls_only_its_files(
    installation: dict[str, Path],
) -> None:
    paths = installation
    root = paths["root"]
    launch_log = root / "launchctl.log"

    run_installation(paths, "--install")
    run_installation(paths, "--status")
    assert paths["executable"].read_bytes() == paths["worker"].read_bytes()
    for name, mode in (("executable", 0o700), ("plist", 0o600), ("page", 0o600), ("userscript", 0o600)):
        assert stat.S_IMODE(paths[name].stat().st_mode) == mode
    plist = plistlib.loads(paths["plist"].read_bytes())
    assert plist["Label"] == LABEL
    assert plist["ProgramArguments"] == [str(paths["executable"])]
    assert plist["WatchPaths"] == [str(paths["downloads"])]
    assert plist["RunAtLoad"] is True

    run_installation(paths, "--install")
    assert launch_log.read_text(encoding="utf-8").splitlines() == ["bootstrap"]

    replacement = root.parent / "Replacement"
    shutil.copytree(paths["mount"], replacement)
    paths["script"] = replacement / paths["script"].relative_to(paths["mount"])
    shutil.rmtree(paths["mount"])
    assert paths["page"].read_bytes() == (PROJECT / PAGE).read_bytes()
    assert paths["userscript"].read_bytes() == (PROJECT / USERSCRIPT).read_bytes()
    reference = "../scripts/trisystems_apple_watch.user.js"
    assert f'<script src="{reference}"></script>' in paths["page"].read_text(encoding="utf-8")
    assert (paths["page"].parent / reference).resolve(strict=True) == paths["userscript"]

    files_to_keep = [
        paths["downloads"] / "Synthetic.workout",
        paths["cloud"] / "Synthetic.workout",
        paths["page"].parent / "Unrelated.txt",
        paths["plist"].with_name("other-agent.plist"),
    ]
    for path in files_to_keep:
        path.write_bytes(b"synthetic fixture")

    run_installation(paths, "--uninstall")
    run_installation(paths, "--status", expected_status=1)
    assert launch_log.read_text(encoding="utf-8").splitlines() == ["bootstrap", "bootout"]
    assert all(not paths[key].exists() for key in ("executable", "plist", "page", "userscript"))
    assert all(path.read_bytes() == b"synthetic fixture" for path in files_to_keep)


def test_failed_bootstrap_rolls_back_fresh_install_and_update(
    installation: dict[str, Path], workers: tuple[Path, Path]
) -> None:
    paths = installation
    root = paths["root"]
    failure = root / "fail-next-bootstrap"
    installed = [paths[key] for key in ("executable", "plist", "page", "userscript")]

    failure.touch()
    run_installation(paths, "--install", expected_status=17)
    run_installation(paths, "--status", expected_status=1)
    assert all(not path.exists() for path in installed)

    run_installation(paths, "--install")
    prior_plist = plistlib.loads(paths["plist"].read_bytes())
    prior_plist["StartInterval"] += 1
    paths["plist"].write_bytes(plistlib.dumps(prior_plist))
    (root / "loaded").write_bytes(paths["plist"].read_bytes())
    original = {path: path.read_bytes() for path in installed}
    shutil.copy2(workers[1], paths["worker"])
    resources = paths["script"].parents[1]
    for resource, update in (
        (PAGE, b"\n<!-- synthetic page update -->\n"),
        (USERSCRIPT, b"\n// synthetic userscript update\n"),
    ):
        with (resources / resource).open("ab") as file:
            file.write(update)

    failure.touch()
    run_installation(paths, "--install", expected_status=17)
    run_installation(paths, "--status")
    assert {path: path.read_bytes() for path in installed} == original
    assert (root / "loaded").read_bytes() == original[paths["plist"]]
    assert (root / "launchctl.log").read_text(encoding="utf-8").splitlines() == [
        "bootstrap failed", "bootstrap", "bootout", "bootstrap failed", "bootstrap"
    ]
