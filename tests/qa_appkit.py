"""Run the real Blood event loop offline. Pass 'device' for libgpod integration."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="pocket-qa-") as directory:
    work = Path(directory)
    for name in ("src", "native"):
        shutil.copytree(root / name, work / name)
    for name in ("package.blood", "package.lock"):
        shutil.copy2(root / name, work)

    # Insert the driver into Pocket's implementation in the disposable build.
    # POCKET_TEST in Jobs.m restricts device discovery and storage to MOCK_DIR.
    mac = work / "native/Mac.m"
    source = mac.read_text()
    for before, after in [
        ("NSUserDefaults.standardUserDefaults", "qaDefaults"),
        ("static BOOL demo, testing;", """static BOOL demo, testing;
static NSUserDefaults *qaDefaults;
static NSInteger qaPlays;"""),
        ("app = [Pocket new];", """qaDefaults = [[NSUserDefaults alloc] initWithSuiteName:NSUUID.UUID.UUIDString];
        if (![NSProcessInfo.processInfo.environment[@"QA_PHASE"] isEqual:@"recover"])
            [qaDefaults registerDefaults:@{@"profile":@"Mock Home"}];
        app = [Pocket new];"""),
        # Full-catalog fixtures bypass lazy browsing in this build only.
        ('if (selection) emit(@"restore",selection);', '''if (selection) emit(@"restore",selection);
    emit(@"catalog",string([NSData dataWithContentsOfFile:local(@"catalog.json")]));
    return;'''),
        ("if (testing) [self smoke];", "[self qa];"),
        ("- (void)receive:(NSString *)action data:(NSData *)data {", """- (void)receive:(NSString *)action data:(NSData *)data {
    if ([action isEqual:@"play"] && [NSProcessInfo.processInfo.environment[@"QA_PHASE"] isEqual:@"clicks"]) {
        NSCAssert([PocketJSON(data)[@"id"] isEqual:@"demo:2"], @"wrong song played");
        ++qaPlays;
        return;
    }
    if ([action isEqual:@"preview"]) {
        NSDictionary *plan = PocketJSON(data);
        if (![NSProcessInfo.processInfo.environment[@"QA_PHASE"] isEqual:@"metadata"] ||
            [plan[@"additions"] intValue] || [plan[@"removals"] intValue] ||
            ![plan[@"update"] isEqual:@[@"Café — Song 1"]]) {
            NSLog(@"FAIL: unexpected preview %@",plan); exit(1);
        }
    }
    if ([action isEqual:@"error"]) {
        NSLog(@"Sync guard: %@", string(data));
        NSString *phase = NSProcessInfo.processInfo.environment[@"QA_PHASE"];
        exit(([@[@"corrupt",@"prune",@"missing"] containsObject:phase] &&
              [string(data) containsString:@"No saved collection"]) ? 0 : 1);
    }"""),
        ("if ([alert runModal]!=NSAlertSecondButtonReturn || busy", """[self qaRespond:alert];
        if ([alert runModal]!=NSAlertSecondButtonReturn || busy"""),
        ("if ([a runModal]!=NSAlertSecondButtonReturn)", """[self qaRespond:a];
    if ([a runModal]!=NSAlertSecondButtonReturn)"""),
        ("status.stringValue = message ?: @\"\";", """status.stringValue = message ?: @"";
    if ([message hasPrefix:@"Sync blocked."]) {
        exit([NSProcessInfo.processInfo.environment[@"QA_PHASE"] isEqual:@"writefail"] ? 0 : 1);
    }
    if ([message hasPrefix:@"Recovery complete"] || [message hasPrefix:@"Sync complete"]) {
        NSCAssert(!busy && !syncing && [sync.title isEqual:@"Review Sync…"], @"controls after work");
        exit(0);
    }"""),
        ("- (void)error:(NSString *)message {", """- (void)error:(NSString *)message {
    if ([NSProcessInfo.processInfo.environment[@"QA_PHASE"] isEqual:@"writefail"]) {
        NSLog(@"Expected save failure: %@",message);
        return;
    }
    NSLog(@"Unexpected error: %@",message); exit(1);"""),
        ("[NSApp activateIgnoringOtherApps:YES];", ""),
        ("- (void)smoke {", (root / "tests/qa_appkit.inc").read_text() + "\n- (void)smoke {"),
    ]:
        assert before in source, before
        source = source.replace(before, after)
    mac.write_text(source)
    jobs = work / "native/Jobs.m"
    assert 'stringByAppendingPathComponent:@"Mock iPod"' in jobs.read_text()
    jobs.write_text("#define POCKET_TEST 1\n" + jobs.read_text())
    subprocess.run(["sh", "native/build.sh", "QA"], cwd=work, check=True)
    support = work / "Pocket Music"
    support.mkdir()
    tracks = [
        dict(id=f"demo:{i}", title=f"Song {i}", album=f"Album {i // 2:03}",
             albumId=str(i // 2), artist="Café", albumArtist="Café", genre="Jazz",
             year=2026, disc=1, number=i % 2 + 1, duration=2000, art="")
        for i in range(101)
    ]
    catalog = dict(tracks=tracks, playlists=[
        dict(title="Mix", art="", ids=["demo:1", "demo:1", "demo:100"])])

    def launch(phase):
        subprocess.run([work / "QA"], cwd=work, check=True, timeout=60,
                       env=dict(os.environ, MOCK_DIR=directory, QA_PHASE=phase))

    def device_test():
        for name in ("ipod", "bridge"):
            shutil.copy2(root / "device" / name, work)
        shutil.copytree(root / "device/Frameworks", work / "Frameworks")
        volume = work / "Mock iPod"
        volume.mkdir()
        control = volume / "iPod_Control"
        db = control / "iTunes/iTunesDB"
        audio = work / "silent.m4a"
        subprocess.run([root / "device/.build/bridge-test", "fixture", volume], check=True)
        shutil.copyfile(root / "audio/fixtures/silence.m4a", audio)
        manifest = work / "manifest.json"
        inspection = json.loads(subprocess.check_output([work / "ipod", "inspect", volume]))
        manifest.write_text(json.dumps(dict(token=inspection["token"],
                                            tracks=[dict(tracks[1], title="Old", path=str(audio))])))
        subprocess.run([work / "ipod", "sync", volume, manifest], check=True, timeout=60)
        original = db.read_bytes()
        song, = (control / "Music").rglob("*.m4a")
        inode = song.stat().st_ino
        (support / "selection.json").write_text('["demo:1"]')
        launch("metadata")
        def inspect():
            row, = json.loads(subprocess.check_output([work / "ipod", "inspect", volume]))["tracks"]
            return row["title"]
        assert inspect() == "Song 1" and song.stat().st_ino == inode
        # Recreate an interruption between the two iTunes directory renames.
        pending = control / ".plex-sync-pending"
        (control / ".plex-sync-backup").rename(pending)
        (control / "iTunes").rename(pending / "iPod_Control/iTunes")
        assert not db.exists()
        launch("recover")
        assert not pending.exists() and db.read_bytes() == original
        assert inspect() == "Old" and song.stat().st_ino == inode
        print("Metadata-only sync and signed-out iPod recovery passed.")

    phases = ("select", "restore", "clicks", "corrupt", "missing", "prune", "writefail", "device") if len(sys.argv) == 1 else sys.argv[1:]
    for phase in phases:
        assert phase in ("select", "restore", "clicks", "corrupt", "prune", "missing", "device", "writefail")
        if phase in ("writefail", "clicks"):
            (support / "selection.json").write_text('["demo:1"]')
        if phase == "select":
            (support / "selection.json").write_text("[]")
        if phase == "missing":
            (support / "selection.json").unlink(missing_ok=True)
        if phase in ("corrupt", "prune"):
            (support / "selection.json").write_bytes(b'["demo:1", "\xff"]')
        (support / "catalog.json").write_text(json.dumps(catalog))
        if phase == "device":
            device_test()
            continue
        launch(phase)
        if phase == "clicks":
            assert (support / "selection.json").read_bytes() == b'["demo:1"]'
            continue
        if phase == "writefail":
            (support / "selection.json").rmdir()
            continue
        if phase in ("corrupt", "prune", "missing"):
            if phase == "missing":
                assert not (support / "selection.json").exists()
            else:
                assert (support / "selection.json").read_bytes() == b'["demo:1", "\xff"]'
            continue
        assert sorted(json.loads((support / "selection.json").read_text())) == ["demo:1", "demo:100"]
        catalog["playlists"][0]["ids"].append("demo:2")
