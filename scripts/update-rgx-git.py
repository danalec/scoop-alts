#!/usr/bin/env python3
"""Update the ``rgx-git`` manifest -- the source build, from the mirror's tip.

The package builds the tree from source on the machine that installs it, so
there is no release archive to pin: the source IS the mirror's live tree.
The manifest therefore carries the tarball of that tree and its digest, and
the version names the tree: the package version in Cargo.toml, the date of
the commit and its short sha.

Nothing here downloads a binary: the tarball is the source, and the digest
is over the source.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import sys
from pathlib import Path
from typing import Any, Dict, Tuple

SCRIPTS_DIR = Path(__file__).parent
sys.path.append(str(SCRIPTS_DIR))

from git_helpers import maybe_auto_commit  # noqa: E402
from manifest_manager import is_forced  # noqa: E402

try:
    import requests
except ImportError:
    requests = None

SOFTWARE_NAME = "rgx-git"
REPO = "danalec/rgx"
TARBALL_URL = f"https://github.com/{REPO}/archive/refs/heads/main.tar.gz"
COMMIT_URL = f"https://api.github.com/repos/{REPO}/commits/main"
TREE_URL = f"https://api.github.com/repos/{REPO}/contents"
BUCKET_FILE = SCRIPTS_DIR.parent / "bucket" / "rgx-git.json"
CARGO_MANIFEST = "Cargo.toml"

CARGO_VERSION_RE = re.compile(r'^version\s*=\s*"([^"]+)"')
SECTION_HEADER_RE = re.compile(r"^\[([^\]]+)\]")


def _headers() -> Dict[str, str]:
    """The headers every API call carries.

    Sending the token keeps the hourly sweep inside GitHub's rate limit.
    """
    headers = {"Accept": "application/vnd.github+json"}
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        headers["Authorization"] = f"Bearer {token}"
    return headers


def _get_json(url: str, timeout: int = 30) -> Any:
    """Fetch and decode a JSON document."""
    response = requests.get(url, timeout=timeout, headers=_headers())
    response.raise_for_status()
    return response.json()


def _get_text(url: str, timeout: int = 30) -> str:
    """Fetch a file through the contents API and return its text."""
    payload = _get_json(url, timeout=timeout)
    return base64.b64decode(payload["content"]).decode("utf-8")


def calculate_sha256(url: str) -> str:
    """Download the source tarball and compute its digest."""
    response = requests.get(url, stream=True, timeout=120)
    response.raise_for_status()
    hasher = hashlib.sha256()
    for chunk in response.iter_content(chunk_size=65536):
        hasher.update(chunk)
    return hasher.hexdigest()


def package_version(manifest: str) -> str:
    """Extract the ``version`` field from the ``[package]`` table of Cargo.toml."""
    in_package = False
    for raw_line in manifest.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        section = SECTION_HEADER_RE.match(line)
        if section:
            in_package = section.group(1).strip() == "package"
            continue
        if in_package:
            match = CARGO_VERSION_RE.match(line)
            if match:
                return match.group(1)
    raise ValueError("no version in [package] of Cargo.toml")


def base_version() -> str:
    """The three-number version the tree's own Cargo.toml carries."""
    manifest = _get_text(f"{TREE_URL}/{CARGO_MANIFEST}?ref=main")
    return package_version(manifest)


def tree_identity() -> Tuple[str, str, str]:
    """The release, the date and the short sha of the tree the mirror carries."""
    commit = _get_json(COMMIT_URL)
    sha = commit["sha"]
    date = commit["commit"]["committer"]["date"][:10].replace("-", "")
    release = base_version()
    return release, date, sha[:7]


def update_manifest(force: bool = False) -> bool:
    """Bring the manifest to the mirror's tip. Returns True when it succeeded."""
    structured_only = os.environ.get("STRUCTURED_ONLY") == "1"
    if not structured_only:
        print(f"🔄 Updating {SOFTWARE_NAME}...")

    if requests is None:
        if not structured_only:
            print("❌ requests module not installed")
        print(
            json.dumps({"updated": False, "name": SOFTWARE_NAME, "error": "requests_not_installed"})
        )
        return False

    try:
        release, date, sha = tree_identity()
    except Exception as error:
        if not structured_only:
            print(f"❌ Failed to read the mirror's tip: {error}")
        print(json.dumps({"updated": False, "name": SOFTWARE_NAME, "error": str(error)}))
        return False

    version = f"{release}+r{date}.{sha}"

    try:
        with open(BUCKET_FILE, "r", encoding="utf-8") as handle:
            manifest = json.load(handle)
    except FileNotFoundError:
        if not structured_only:
            print(f"❌ Manifest file not found: {BUCKET_FILE}")
        print(json.dumps({"updated": False, "name": SOFTWARE_NAME, "error": "manifest_not_found"}))
        return False
    except json.JSONDecodeError as error:
        if not structured_only:
            print(f"❌ Invalid JSON in manifest: {error}")
        print(
            json.dumps({"updated": False, "name": SOFTWARE_NAME, "error": "invalid_manifest_json"})
        )
        return False

    if manifest.get("version") == version and not force:
        if not structured_only:
            print(f"✅ {SOFTWARE_NAME} is already up to date (v{version})")
        print(json.dumps({"updated": False, "name": SOFTWARE_NAME, "version": version}))
        return True

    if not structured_only:
        print(f"📥 The mirror carries {version}. Hashing the source tarball...")

    try:
        digest = calculate_sha256(TARBALL_URL)
    except Exception as error:
        if not structured_only:
            print(f"❌ Failed to download and hash the source: {error}")
        print(
            json.dumps({"updated": False, "name": SOFTWARE_NAME, "error": f"hash_failed: {error}"})
        )
        return False

    manifest["version"] = version
    manifest["url"] = TARBALL_URL
    manifest["hash"] = f"sha256:{digest}"

    with open(BUCKET_FILE, "w", encoding="utf-8") as handle:
        json.dump(manifest, handle, indent=2, ensure_ascii=False)
        handle.write("\n")

    if not structured_only:
        print(f"✅ Updated {SOFTWARE_NAME}: {version}")
    print(json.dumps({"updated": True, "name": SOFTWARE_NAME, "version": version}))
    maybe_auto_commit(SOFTWARE_NAME, str(BUCKET_FILE), sys.argv)
    return True


def main() -> int:
    if not update_manifest(force=is_forced()):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
