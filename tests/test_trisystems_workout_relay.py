"""Exercise the macOS relay with Firefox metadata and native WorkoutKit data."""

from __future__ import annotations

import os
import platform
import plistlib
import shutil
import subprocess
from pathlib import Path

import pytest


RELAY_SOURCE = Path(__file__).resolve().parents[1] / "macos/TriSystemsWorkoutRelay.swift"
WHERE_FROMS = "com.apple.metadata:kMDItemWhereFroms"
QUARANTINE = "com.apple.quarantine"
TRISYSTEMS_BLOB = "blob:https://app.trisystems.ru/00000000-0000-4000-8000-000000000001"
TRISYSTEMS_PAGE = "https://app.trisystems.ru/"

@pytest.fixture(scope="module")
def relay(tmp_path_factory: pytest.TempPathFactory) -> Path:
    macos = platform.mac_ver()[0]
    if not macos or int(macos.split(".")[0]) < 15:
        pytest.skip("The native workout relay requires macOS 15 or newer")
    xcrun = shutil.which("xcrun")
    if xcrun is None:
        pytest.skip("Apple xcrun is unavailable")
    swift = subprocess.run([xcrun, "--find", "swiftc"], capture_output=True, timeout=10)
    if swift.returncode != 0:
        pytest.skip("Apple Swift toolchain is unavailable")

    build = tmp_path_factory.mktemp("workout-relay-build")
    executable = build / "relay"
    result = subprocess.run(
        [
            xcrun, "swiftc", "-module-cache-path", build / "swift-cache",
            RELAY_SOURCE, "-o", executable,
        ],
        capture_output=True,
        text=True,
        timeout=120,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return executable


@pytest.fixture(scope="module")
def workout_data(relay: Path) -> tuple[bytes, bytes, bytes]:
    # Use WorkoutKit to serialize fictional plans generated entirely in the test.
    build = relay.parent
    source = build / "GenerateTestWorkouts.swift"
    source.write_text("""
import Foundation
import WorkoutKit

func demoRun(seconds: Double) -> WorkoutPlan {
    let step = WorkoutStep(goal: .time(seconds, .seconds))
    let block = IntervalBlock(steps: [IntervalStep(.work, step: step)], iterations: 1)
    return WorkoutPlan(.custom(CustomWorkout(
        activity: .running, location: .outdoor, displayName: "Demo Run", blocks: [block]
    )))
}

let workouts = [
    demoRun(seconds: 38),
    demoRun(seconds: 73),
    WorkoutPlan(.goal(SingleGoalWorkout(activity: .running, location: .outdoor, goal: .open))),
]
for (workout, filename) in zip(workouts, CommandLine.arguments.dropFirst()) {
    try workout.dataRepresentation.write(to: URL(fileURLWithPath: filename))
}
""", encoding="utf-8")
    first, second, single_goal = [build / name for name in ("first", "second", "single-goal")]
    result = subprocess.run(
        ["xcrun", "swift", "-module-cache-path", build / "swift-cache", source, first, second, single_goal],
        capture_output=True,
        text=True,
        timeout=90,
        check=False,
    )
    assert result.returncode == 0, result.stdout + result.stderr
    return first.read_bytes(), second.read_bytes(), single_goal.read_bytes()


@pytest.fixture
def folders(tmp_path: Path) -> tuple[Path, Path]:
    downloads = tmp_path / "Downloads"
    destination = tmp_path / "Destination"
    downloads.mkdir()
    destination.mkdir()
    return downloads, destination


def write_download(path: Path, content: bytes, *where_froms: str) -> Path:
    path.write_bytes(content)
    if where_froms:
        metadata = plistlib.dumps(list(where_froms), fmt=plistlib.FMT_BINARY)
        set_attribute(path, WHERE_FROMS, metadata)
    return path


def set_attribute(path: Path, name: str, metadata: bytes) -> None:
    xattr = shutil.which("xattr", path=os.defpath)
    assert xattr is not None, "macOS xattr is unavailable"
    subprocess.run(
        [xattr, "-wx", name, metadata.hex(), path],
        check=True,
        timeout=10,
    )


def scan(relay: Path, downloads: Path, destination: Path) -> None:
    result = subprocess.run(
        [relay, "--downloads", downloads, "--destination", destination],
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert result.returncode == 0, result.stdout + result.stderr


def delivered(destination: Path) -> dict[str, bytes]:
    return {path.name: path.read_bytes() for path in destination.glob("*.workout")}


def test_relays_only_complete_custom_workouts_from_trisystems(
    relay: Path, folders: tuple[Path, Path], workout_data: tuple[bytes, bytes, bytes]
) -> None:
    downloads, destination = folders
    first, second, single_goal = workout_data
    write_download(downloads / "TriSystems - Demo Run.workout", first, TRISYSTEMS_BLOB, TRISYSTEMS_PAGE)
    for name, where_froms in [
        ("TriSystems - Foreign.workout", ("blob:https://example.com/asset",)),
        ("TriSystems - Lookalike.workout", ("blob:https://app.trisystems.ru.example.com/asset",)),
        ("TriSystems - Referrer.workout", ("https://example.com/asset", TRISYSTEMS_BLOB)),
        ("TriSystems - Page.workout", (TRISYSTEMS_PAGE,)),
        ("TriSystems - No provenance.workout", ()),
        ("Old export.workout", ()),
        ("Demo Run from elsewhere.workout", (TRISYSTEMS_BLOB,)),
        ("TriSystems - Partial.workout.part", (TRISYSTEMS_BLOB,)),
    ]:
        write_download(downloads / name, second, *where_froms)
    write_download(downloads / "TriSystems - Invalid.workout", b"invalid", TRISYSTEMS_BLOB)
    write_download(downloads / "TriSystems - Single goal.workout", single_goal, TRISYSTEMS_BLOB)
    malformed = write_download(downloads / "TriSystems - Malformed.workout", second)
    set_attribute(malformed, WHERE_FROMS, b"invalid")
    (downloads / "TriSystems - Symlink.workout").symlink_to(downloads / "Demo Run from elsewhere.workout")
    originals = {path.name: path.read_bytes() for path in downloads.iterdir()}

    scan(relay, downloads, destination)

    assert delivered(destination) == {"Demo Run.workout": first}
    assert {path.name: path.read_bytes() for path in downloads.iterdir()} == originals


def test_chrome_requires_exact_single_origin_and_quarantine_agent(
    relay: Path, folders: tuple[Path, Path], workout_data: tuple[bytes, bytes, bytes]
) -> None:
    downloads, destination = folders
    accepted, rejected, _ = workout_data
    for title, where_froms, agent in [
        ("Chrome download", (TRISYSTEMS_PAGE,), "Chrome"),
        ("Missing quarantine", (TRISYSTEMS_PAGE,), None),
        ("Firefox agent", (TRISYSTEMS_PAGE,), "Firefox"),
        ("Different agent", (TRISYSTEMS_PAGE,), "Chrome Dev"),
        ("Foreign referrer", ("https://example.com/download", TRISYSTEMS_PAGE), "Chrome"),
        ("Subdomain", ("https://demo.app.trisystems.ru/",), "Chrome"),
        ("Different path", (TRISYSTEMS_PAGE + "training",), "Chrome"),
        ("Extra entry", (TRISYSTEMS_PAGE, "https://example.com/"), "Chrome"),
    ]:
        content = accepted if title == "Chrome download" else rejected
        path = write_download(downloads / f"TriSystems - {title}.workout", content, *where_froms)
        if agent is not None:
            set_attribute(path, QUARANTINE, f"0081;5f000000;{agent};00000000-0000-4000-8000-000000000003".encode("utf-8"))

    scan(relay, downloads, destination)

    assert delivered(destination) == {"Demo Run.workout": accepted}


def test_preserves_different_workouts_with_colliding_filenames(
    relay: Path, folders: tuple[Path, Path], workout_data: tuple[bytes, bytes, bytes]
) -> None:
    downloads, destination = folders
    first, second, _ = workout_data
    original = write_download(
        downloads / "TriSystems - Demo Run.workout", first, TRISYSTEMS_BLOB,
    )

    scan(relay, downloads, destination)
    first_delivery = delivered(destination)
    assert first_delivery == {"Demo Run.workout": first}

    original.write_bytes(second)
    scan(relay, downloads, destination)
    second_delivery = delivered(destination)
    assert sorted(second_delivery.values()) == sorted([first, second])
    assert all(second_delivery[path] == data for path, data in first_delivery.items())
    assert original.read_bytes() == second


def test_rescan_does_not_recreate_a_deleted_delivery(
    relay: Path, folders: tuple[Path, Path], workout_data: tuple[bytes, bytes, bytes]
) -> None:
    downloads, destination = folders
    first, _, _ = workout_data
    source = write_download(
        downloads / "TriSystems - Demo Run.workout", first, TRISYSTEMS_BLOB,
    )
    scan(relay, downloads, destination)
    first_delivery = delivered(destination)
    assert first_delivery == {"Demo Run.workout": first}
    repeated = write_download(
        downloads / "TriSystems - Demo Run(1).workout", first,
        "blob:https://app.trisystems.ru/00000000-0000-4000-8000-000000000002",
    )
    scan(relay, downloads, destination)
    assert delivered(destination) == first_delivery

    (destination / "Demo Run.workout").unlink()
    scan(relay, downloads, destination)

    assert delivered(destination) == {}
    assert source.read_bytes() == repeated.read_bytes() == first
