#!/usr/bin/env python3
"""Install this application's narrowly scoped Ego native host and unpacked extension."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shlex
import shutil
import subprocess
import tempfile
import uuid


def install(app, ego, support):
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    with (app / "Contents/Info.plist").open("rb") as stream:
        if plistlib.load(stream).get("CFBundleIdentifier") != "io.github.jiulifirm.bastion":
            raise RuntimeError("Unexpected application identifier")
    with (ego / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if info.get("CFBundleIdentifier") != "com.citrolabs.ego.lite":
        raise RuntimeError("Unexpected browser identifier")
    source = app / "Contents/Resources/ego-extension"
    manifest = json.loads((source / "manifest.json").read_text())
    public_portal = ["https://bastion.example.com/*"]
    if manifest.get("host_permissions") not in (public_portal, public_portal + ["https://bastion-internal.example.com/*"]) or \
            set(manifest.get("permissions", [])) != {"nativeMessaging", "storage", "scripting"}:
        raise RuntimeError("Unexpected extension permissions")
    public_key = base64.b64decode(manifest["key"], validate=True)
    extension_id = "".join(chr(97 + int(value, 16)) for value in hashlib.sha256(public_key).hexdigest()[:32])
    directory = support / "Bastion"
    launcher = directory / "native-host"
    binary = app / "Contents/MacOS/Bastion"
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise RuntimeError("Native executable missing")
    # Ego 0.6.2.5 uses Chrome's native-host registry, despite its separate application data directory.
    # The host still requires a signed Ego parent; this does not authorize Chrome to use it.
    registration = support / "Google/Chrome/NativeMessagingHosts/io.github.jiulifirm.bastion.json"
    host = {"name": "io.github.jiulifirm.bastion", "description": "Bastion Ego communication host",
            "path": str(launcher), "type": "stdio", "allowed_origins": [f"chrome-extension://{extension_id}/"]}
    if registration.is_symlink():
        raise RuntimeError("Refusing a symlinked native-host registration")
    if registration.exists():
        previous = json.loads(registration.read_text())
        if previous.get("name") != host["name"] or previous.get("allowed_origins") != host["allowed_origins"]:
            raise RuntimeError("Refusing to replace a different native-host registration")
    if directory.is_symlink():
        raise RuntimeError("Refusing a symlinked application support directory")
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    if directory.stat().st_uid != os.getuid():
        raise RuntimeError("Application support directory belongs to another user")
    directory.chmod(0o700)
    target = directory / "ego-extension"
    staged = Path(tempfile.mkdtemp(prefix=".extension-", dir=directory))
    shutil.copytree(source, staged, dirs_exist_ok=True)
    backup = None
    try:
        if target.exists() or target.is_symlink():
            if target.is_symlink():
                raise RuntimeError("Refusing to replace a symlinked extension directory")
            backup = directory / ("retired-extension-" + uuid.uuid4().hex)
            target.rename(backup)
        staged.rename(target)
    except Exception:
        if backup and not target.exists():
            backup.rename(target)
        raise

    def atomic(path, value, mode=0o600):
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.is_symlink():
            raise RuntimeError("Refusing a symlinked installation file")
        fd, temporary = tempfile.mkstemp(prefix=".bastion-", dir=path.parent)
        try:
            with os.fdopen(fd, "w") as stream:
                stream.write(value)
            os.chmod(temporary, mode)
            os.replace(temporary, path)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)

    atomic(launcher, "#!/bin/sh\nexec " + shlex.quote(str(binary)) + ' --native-messaging "$@"\n', 0o700)
    atomic(registration, json.dumps(host, indent=2) + "\n")
    return {"extension_id": extension_id, "extension_directory": str(target), "native_host_manifest": str(registration)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=Path("/Applications/Bastion.app"))
    parser.add_argument("--ego", type=Path, default=Path("/Applications/ego lite.app"))
    args = parser.parse_args()
    result = install(args.app.resolve(), args.ego.resolve(), Path.home() / "Library/Application Support")
    print(json.dumps(result, ensure_ascii=False, indent=2))
