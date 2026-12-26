"""Derive only the app's private Keychain identity from a Developer ID profile."""
from datetime import datetime, timezone
from pathlib import Path
import plistlib
import sys


def entitlements(profile, bundle):
    team, = profile["TeamIdentifier"]
    prefix, = profile["ApplicationIdentifierPrefix"]
    app_id = prefix + "." + bundle
    allowed = profile["Entitlements"]
    if (not profile.get("ProvisionsAllDevices") or
            profile["ExpirationDate"].replace(tzinfo=timezone.utc) <= datetime.now(timezone.utc) or
            allowed.get("com.apple.application-identifier") != app_id or
            allowed.get("com.apple.developer.team-identifier") != team or
            allowed.get("get-task-allow") or allowed.get("com.apple.security.get-task-allow")):
        raise ValueError("Expected an unexpired Developer ID profile for " + bundle)
    # The application identifier is itself a private Keychain access group.
    return {"com.apple.application-identifier": app_id, "com.apple.developer.team-identifier": team}


if __name__ == "__main__":
    profile, info, output = map(Path, sys.argv[1:])
    output.write_bytes(plistlib.dumps(entitlements(
        plistlib.loads(profile.read_bytes()), plistlib.loads(info.read_bytes())["CFBundleIdentifier"])))
