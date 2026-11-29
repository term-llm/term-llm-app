#!/usr/bin/env python3
"""Put the pinned WebRTC framework's dSYM into iOS archives.

The stasel/WebRTC binary package ships a stripped framework; its debug symbols
are a separate release asset. Without them App Store Connect cannot symbolicate
crashes inside WebRTC ("Upload Symbols Failed ... WebRTC.framework").

``embed`` is the TermLLM target's install-only build phase: during an iOS
device archive (locally or in Xcode Cloud) it downloads the pinned dSYM once
into a cache, verifies its checksum and that its UUIDs match the framework
being shipped, and copies it into ``DWARF_DSYM_FOLDER_PATH`` so the archive's
``dSYMs/`` carries it. ``fetch`` only fills the cache.

Bumping the WebRTC package requires updating ``PIN`` below; ``embed`` fails
when ``Package.resolved`` names a different revision.
"""

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

PIN = {
    "release": "155.0.0",
    "revision": "44f36788497f701bc8c0306de3a1c2511d56019d",
    "url": "https://github.com/stasel/WebRTC/releases/download/155.0.0/WebRTC-M155-dSYM.zip",
    "sha256": "3efc769b840eca265be031005687eb2ddbd81a3871581664cb311c67830691d3",
    "slice": "WebRTC-ios-arm64.dSYM",
}
DSYM_NAME = "WebRTC.framework.dSYM"
PACKAGE_RESOLVED = "TermLLM.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
OPTIONAL_ENV = "TERMLLM_WEBRTC_DSYM_OPTIONAL"


class DSYMError(Exception):
    pass


def cache_root(env):
    configured = env.get("TERMLLM_WEBRTC_DSYM_CACHE")
    if configured:
        return Path(configured)
    return Path(env.get("HOME", "~")).expanduser() / "Library/Caches/term-llm/webrtc-dsym"


def cached_dsym(env, pin=PIN):
    return cache_root(env) / pin["release"] / pin["slice"]


def should_embed(env):
    """Only device archives ship WebRTC to App Store Connect."""
    return env.get("ACTION") == "install" and env.get("PLATFORM_NAME") == "iphoneos"


def resolved_revision(path):
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    for pin in data.get("pins", []):
        if pin.get("identity") == "webrtc":
            return pin.get("state", {}).get("revision")
    raise DSYMError(f"{path} has no webrtc package pin")


def parse_uuids(output):
    """UUID → arch from `dwarfdump --uuid` output."""
    return {m.group(1).upper(): m.group(2)
            for m in re.finditer(r"UUID: ([0-9A-Fa-f-]{36}) \(([^)]+)\)", output)}


def uuids(path, run=subprocess.run):
    result = run(["xcrun", "dwarfdump", "--uuid", str(path)], capture_output=True, text=True)
    if result.returncode != 0:
        raise DSYMError(f"dwarfdump failed for {path}: {result.stderr.strip()}")
    found = parse_uuids(result.stdout)
    if not found:
        raise DSYMError(f"no UUIDs in {path}")
    return found


def safe_members(names, prefix):
    """Zip entries under ``prefix/``; any unsafe path rejects the archive."""
    chosen = []
    for name in names:
        parts = Path(name).parts
        if name.startswith("/") or ".." in parts:
            raise DSYMError(f"unsafe path in dSYM archive: {name!r}")
        if parts and parts[0] == prefix and not name.endswith("/"):
            chosen.append(name)
    if not chosen:
        raise DSYMError(f"{prefix} not found in dSYM archive")
    return chosen


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def fetch(env, pin=PIN, download=None):
    """Return the cached slice dSYM, downloading and verifying it if needed."""
    target = cached_dsym(env, pin)
    if (target / "Contents/Resources/DWARF/WebRTC").is_file():
        return target
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent, prefix=".fetch-") as scratch:
        archive = Path(scratch) / "dsym.zip"
        print(f"Downloading WebRTC {pin['release']} dSYM: {pin['url']}", file=sys.stderr)
        (download or _download)(pin["url"], archive)
        actual = sha256_file(archive)
        if actual != pin["sha256"]:
            raise DSYMError(f"WebRTC dSYM checksum mismatch: expected {pin['sha256']}, got {actual}")
        extracted = Path(scratch) / "out"
        with zipfile.ZipFile(archive) as bundle:
            for member in safe_members(bundle.namelist(), pin["slice"]):
                bundle.extract(member, extracted)
        archive.unlink()
        shutil.rmtree(target, ignore_errors=True)
        os.replace(extracted / pin["slice"], target)
    return target


def _download(url, destination):
    # curl uses the system trust store; Xcode's bundled Python may not.
    result = subprocess.run(["/usr/bin/curl", "-fsSL", "--retry", "3", "--max-time", "900",
                             "-o", str(destination), url], capture_output=True, text=True)
    if result.returncode != 0:
        raise DSYMError(f"download failed ({result.returncode}): {result.stderr.strip()}")


def framework_binary(env):
    candidates = [Path(env.get("BUILT_PRODUCTS_DIR", "")) / "WebRTC.framework/WebRTC"]
    if env.get("TARGET_BUILD_DIR") and env.get("FRAMEWORKS_FOLDER_PATH"):
        candidates.append(Path(env["TARGET_BUILD_DIR"]) / env["FRAMEWORKS_FOLDER_PATH"] / "WebRTC.framework/WebRTC")
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise DSYMError("WebRTC.framework binary not found in " + ", ".join(map(str, candidates)))


def embed(env, run=subprocess.run, download=None, pin=PIN):
    if not should_embed(env):
        print("WebRTC dSYM: not an iOS device archive; skipping.")
        return None
    revision = resolved_revision(Path(env["SRCROOT"]) / PACKAGE_RESOLVED)
    if revision != pin["revision"]:
        raise DSYMError(f"WebRTC package is pinned to {revision}, but scripts/webrtc/webrtc_dsym.py "
                        f"expects {pin['revision']}; update PIN for the new release's dSYM asset")
    binary = framework_binary(env)
    source = fetch(env, pin, download)
    shipped, symbols = uuids(binary, run), uuids(source / "Contents/Resources/DWARF/WebRTC", run)
    missing = sorted(set(shipped) - set(symbols))
    if missing:
        raise DSYMError(f"WebRTC dSYM does not match the shipped framework (missing UUIDs {missing})")
    destination = Path(env["DWARF_DSYM_FOLDER_PATH"]) / DSYM_NAME
    shutil.rmtree(destination, ignore_errors=True)
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(source, destination)
    print(f"WebRTC dSYM: copied {', '.join(sorted(shipped))} to {destination}")
    return destination


def main(argv, env=os.environ):
    command = argv[1] if len(argv) > 1 else ""
    try:
        if command == "fetch":
            print(fetch(env))
        elif command == "embed":
            embed(env)
        else:
            print("usage: webrtc_dsym.py fetch|embed", file=sys.stderr)
            return 2
    except (DSYMError, OSError, ValueError) as error:
        if command == "embed" and env.get(OPTIONAL_ENV) == "1":
            print(f"warning: {error}")
            return 0
        print(f"error: {error} (set {OPTIONAL_ENV}=1 to archive without WebRTC symbols)")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
