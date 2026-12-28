"""Check compiler-reported authority and typed errors on Pocket's critical paths."""
import argparse
import difflib
import json
import re
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
REPORT = ROOT / "docs/effects.md"
VERSION = "0.0.22"
# Keep the paths to device writes, credentials, and media visible in review.
BOUNDARIES = {
    ".": ("pocket", "toggle screen accept_page grid_target advance save preview handle"),
    "ui": ("pocket", "desktop_draw desktop_action rename_action song_navigate search_action search_tick search_reply remote_action remote_viewport request "
           "worker_args playlist_input playlist_drag playlist_target_add playlist_submit playlist_save_reply playlist_sync_toggle playlist_plan pod_collection send_pending connect_worker signin_step save_collection restore_collection close_ready "
           "pixel_average read_pixels cover_step resource_reply resource_pump playback_tick playback_step plex_playback_step now_action now_input now_publish start_decoder decoder_step device_notice watch_devices "
           "pod_install pod_review pod_action pod_start pod_step preload_step prepare_additions stage_batch stage_step stage_drained "
           "copy_step background_step checkpoint_copy "
           "pause_copy restore_copy prepare_desktop pocket_live_resize poll_desktop run_desktop"),
    "plex": ("plexcatalog", "open_account switch_profile page_request image_url fetch_page song_group create"),
    "audio": ("trackaudio", "audio_digest cached cover run convert"),
    "device": ("ipodsync", "validate validate_playlists playlist_writes verify_edits database_hash identity video_model stage_file stage_audio stage_batch receive discard_stream recover publish sync"),
}


def package(directory, dest):
    src = ROOT / directory
    shutil.copytree(src / "src", dest / "src")
    shutil.copy(src / "package.blood", dest)
    if directory == "ui":
        for source in (ROOT / "src").glob("*.blood"):
            if not source.name.endswith("_tests.blood"):
                shutil.copy(source, dest / "src")
        shutil.copy(src / "package.lock", dest)
    if f'toolchain: "{VERSION}"' not in (dest / "package.blood").read_text():
        raise SystemExit(f"{directory}: expected a Blood {VERSION} toolchain pin")


def expect_refusal(folder, namespace, source, diagnostic, reason):
    probe = folder / "src/effect_probe.blood"
    probe.write_text(f"namespace {namespace}\n{source}\n")
    result = subprocess.run(["blood", "check", "--json"], cwd=folder, text=True, capture_output=True)
    report = json.loads(result.stdout)
    messages = [msg.splitlines()[0] for msg in report["diagnostics"]]
    if (result.returncode <= 0 or report["ok"] or not any(
            msg.startswith(f"[check] rejected {diagnostic}:") and
            f"src/{probe.name}:2:" in msg and reason in msg for msg in messages)):
        raise SystemExit(f"Expected {diagnostic} at {probe.name}:\n{messages}\n{result.stderr}")
    print(f"Expected refusal: {namespace} · {diagnostic} · {reason}")


def expect_cap_refusal(folder):
    (folder / "src/effect_probe.blood").unlink()
    shell = folder / "src/shell.blood"
    source = shell.read_text()
    anchor = "let result = run_desktop(config)"
    if source.count(anchor) != 1:
        raise SystemExit("Update the UI capability probe for the new entry point")
    shell.write_text(source.replace(anchor, 'std.sys.Stdio.eprintln("test")\n        ' + anchor))
    result = subprocess.run(["blood", "check", "--json"], cwd=folder, text=True, capture_output=True)
    report = json.loads(result.stdout)
    if result.returncode <= 0 or report["ok"] or not any(
            msg.startswith("[access] rejected service_wiring:") and
            "capability `.Stdio`" in msg and "pocket.main" in msg for msg in report["diagnostics"]):
        raise SystemExit(f"UI package must refuse Stdio: {report['diagnostics']}")
    print("Expected refusal: pocket.main · package capability · .Stdio")


def inspect(directory, namespace, names):
    with tempfile.TemporaryDirectory(prefix="Pocket-effects-") as tmp:
        folder = Path(tmp)
        package(directory, folder)
        caps = re.findall(r"^\s*caps:\s*(\[[^\]]*\])", (folder / "package.blood").read_text(), re.M)
        if len(caps) != 1:
            raise SystemExit(f"{directory}: expected an explicit package capability list")
        print(f"{directory} · caps: {caps[0]}")
        subprocess.run(["blood", "check"], cwd=folder, check=True)
        symbols = [f"{namespace}.{name}" for name in names.split()]
        raw = subprocess.check_output(["blood", "show", "--json", "--sig", *symbols], cwd=folder)
        rows = json.loads(raw)["items"]
        by_name = {item["name"]: item["text"] for item in rows}
        signatures = [by_name[name] for name in symbols]
        print("\n".join(signatures))
        if directory == "ui":
            # The probes call actual application code in a disposable package.
            expect_refusal(folder, namespace, "fn denied(d:Desktop) fails { std.sys.IoError } "
                           '{ save_collection(d,"/test")? }', "service_wiring", "std.sys.Fs")
            expect_refusal(folder, namespace, "fn unchecked(d:Desktop) needs { std.sys.Fs } "
                           '{ save_collection(d,"/test")? }', "unhandled_failure", "std.sys.IoError")
            expect_refusal(folder, namespace, "fn denied() fails { std.sys.IoError } "
                           '{ let c = connect_worker("/test",false)?; close_worker(move c) }',
                           "service_wiring", "std.sys.Process")
            expect_refusal(folder, namespace, "fn denied(mut deck:Deck) { deck.pause() }",
                           "service_wiring", "DeckAudio")
            expect_cap_refusal(folder)
        if directory == "plex":
            expect_refusal(folder, namespace, "fn denied(req:PlaylistCreate) needs { Plex } "
                           '{ let _ = create(req) }', "service_wiring", "PlexPlaylist")
            expect_refusal(folder, namespace, "fn denied() fails { std.json.Bad } "
                           '{ let _ = fetch_page("/test",0,1,false)? }', "service_wiring", "Plex")
        if directory == "device":
            expect_refusal(folder, namespace, "fn denied() fails { Failure,std.sys.IoError } "
                           '{ let _ = stage_file("from","to")? }', "service_wiring", "std.sys.Fs")
        return caps[0], "\n".join(signatures)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--write", action="store_true", help="regenerate the reviewed signatures")
    args = parser.parse_args()
    version = subprocess.check_output(["blood", "--version"], cwd=ROOT, text=True).strip()
    if version.split()[1] != VERSION:
        raise SystemExit(f"Expected Blood {VERSION}; got {version}")
    print(version)
    report = f"""# Pocket effect boundaries · Blood {VERSION}

Run `python3 tests/effects.py` to check the five packages and compare these
signatures with `blood show --sig`. Eight deliberately invalid callers must be
rejected: collection and device writes without filesystem authority, an
undeclared save error, worker startup without process authority, and calls
without the required playback or Plex services. One probe checks that the
Plex catalog service alone cannot create a playlist. Another adds
standard error output to the UI entry point. Even though it provides
`std.sys.Host`, its package ceiling excludes `.Stdio`. These checks only compile
the callers. After an intentional change, regenerate with
`python3 tests/effects.py --write` and review the diff before committing.

`needs` lists the services a caller must supply. `fails` lists errors that can
escape the function. `provide` supplies services at a root, such as `main`
or a test. For example, the collection tests supply `std.sys.MemFs` in place
of the live filesystem. Rendering and navigation can update state and queue
requests without having permission to start processes themselves.

Follow a request from [session.blood](../ui/src/session.blood) to
[connection.blood](../ui/src/connection.blood): `request` queues a typed
`WorkerRequest`. The adapter converts it into arguments and derives media
paths from a scratch directory and serial number. `connect_worker` needs
`std.sys.Process` to spawn the worker. `send_pending` can write to an
existing pipe through its `Connection` argument. A signature with no
`needs` clause can still use capabilities passed as values.

Each `caps` list limits standard host services in that package. It does
not sandbox foreign code. For example, Plex uses native URLSession and
Keychain bindings even with `caps: []`. The isolated UI test executable
adds `.Stdio` for progress reporting.

These are selected boundaries. A service can expose several operations.
The compiler checks authority and error propagation across Blood calls.
Native implementations, process arguments, remote input, and the correctness
of a sync plan still require validation and integration tests.
"""
    for directory, (namespace, names) in BOUNDARIES.items():
        caps, signatures = inspect(directory, namespace, names)
        title = directory if directory != "." else "Shared core"
        report += f"\n## {title}\n\n`caps: {caps}`\n\n```blood\n{signatures}\n```\n"
    if args.write:
        REPORT.parent.mkdir(exist_ok=True)
        REPORT.write_text(report)
    elif REPORT.read_text() != report:
        diff = difflib.unified_diff(REPORT.read_text().splitlines(), report.splitlines(), lineterm="")
        raise SystemExit("Effect boundaries changed:\n" + "\n".join(diff))


if __name__ == "__main__":
    main()
