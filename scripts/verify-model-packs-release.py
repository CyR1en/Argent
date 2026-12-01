#!/usr/bin/env python3
"""Verify that the model packs this build pins are publicly downloadable and are
the pinned files: the mask models pack (MaskModelPack.current, against
MaskModelPackPins's byte count and SHA-256) and every part of Remove's model
(RemoveModelPack.current, against RemoveModelPackPins's).

Streams each file directly from its pinned HTTPS URL without authentication
headers (so draft or private assets fail) and without writing it to disk. Used
by .github/workflows/release.yml to prevent publishing a nightly or release
whose pinned packs are missing or mismatched: a build that offers a download
which is not there is never published.
"""

from __future__ import annotations

import argparse
import datetime
import email.utils
import hashlib
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple


class Asset(NamedTuple):
    """One pinned release asset: what it is called in a message, where it is, and what it must be."""

    label: str
    url: str
    bytes: int
    sha256: str


def parse_pins(repo_root: pathlib.Path) -> tuple[str, int, str]:
    pack_swift = (repo_root / "Sources/ArgentRoll/MaskModelPack.swift").read_text(encoding="utf-8")
    pins_swift = (repo_root / "Sources/ArgentRoll/MaskModelPackPins.swift").read_text(encoding="utf-8")

    current_match = re.search(
        r"public\s+static\s+let\s+current\s*=\s*MaskModelPack\s*\((?:[^()]|\([^()]*\))*\)",
        pack_swift,
    )
    if not current_match:
        raise ValueError("could not find MaskModelPack.current in Sources/ArgentRoll/MaskModelPack.swift")

    url_match = re.search(r'url:\s*URL\s*\(\s*string:\s*"([^"]+)"\s*\)', current_match.group(0))
    if not url_match:
        raise ValueError("could not find pinned URL in MaskModelPack.current")
    url = url_match.group(1)
    if not url.startswith("https://"):
        raise ValueError(f"pinned URL must use https://, got {url!r}")

    bytes_match = re.search(r"static\s+let\s+bytes\s*:\s*Int64\s*=\s*([0-9_]+)", pins_swift)
    sha_match = re.search(r'static\s+let\s+sha256\s*=\s*"([0-9a-f]{64})"', pins_swift)
    if not bytes_match or not sha_match:
        raise ValueError("could not find bytes or sha256 in Sources/ArgentRoll/MaskModelPackPins.swift")

    expected_bytes = int(bytes_match.group(1).replace("_", ""))
    expected_sha256 = sha_match.group(1)
    if expected_bytes <= 0:
        raise ValueError(f"pinned bytes must be positive, got {expected_bytes}")
    return url, expected_bytes, expected_sha256


def parse_remove_pins(repo_root: pathlib.Path) -> list[Asset]:
    """Remove's model's parts, in order: the URL RemoveModelPack.current gives each, and RemoveModelPackPins's size and SHA-256."""
    pack_swift = (repo_root / "Sources/ArgentRoll/RemoveModelPack.swift").read_text(encoding="utf-8")
    pins_swift = (repo_root / "Sources/ArgentRoll/RemoveModelPackPins.swift").read_text(encoding="utf-8")

    current_match = re.search(r"public\s+static\s+let\s+current\s*=\s*RemoveModelPack\s*\(", pack_swift)
    if not current_match:
        raise ValueError("could not find RemoveModelPack.current in Sources/ArgentRoll/RemoveModelPack.swift")
    # Each part's URL is the same but for its number, which the Swift writes as `\(index + 1)`.
    url_match = re.search(r'URL\s*\(\s*string:\s*"([^"\\]+)\\\(index \+ 1\)"\s*\)', pack_swift[current_match.end():])
    if not url_match:
        raise ValueError("could not find the parts' pinned URL in RemoveModelPack.current")
    prefix = url_match.group(1)
    if not prefix.startswith("https://"):
        raise ValueError(f"pinned URL must use https://, got {prefix!r}")

    pins = re.findall(r'\(\s*bytes:\s*([0-9_]+)\s*,\s*sha256:\s*"([0-9a-f]{64})"\s*\)', pins_swift)
    if not pins:
        raise ValueError("could not find any part's bytes and sha256 in Sources/ArgentRoll/RemoveModelPackPins.swift")
    assets = []
    for index, (raw_bytes, sha256) in enumerate(pins, start=1):
        expected_bytes = int(raw_bytes.replace("_", ""))
        if expected_bytes <= 0:
            raise ValueError(f"pinned bytes must be positive, got {expected_bytes} for part {index}")
        # A release takes no file of 2 GiB or more: a part pinned larger could never be uploaded.
        if expected_bytes >= 2 << 30:
            raise ValueError(f"part {index} is pinned at {expected_bytes} bytes, and a release asset must be under 2 GiB")
        assets.append(Asset(f"Remove's model pack, part {index} of {len(pins)}", f"{prefix}{index}", expected_bytes, sha256))
    if len({asset.sha256 for asset in assets}) != len(assets):
        raise ValueError("two parts of Remove's model pack are pinned with the same SHA-256")
    return assets


def head_content_length(url: str, label: str = "mask models pack") -> int | None:
    proc = subprocess.run(
        [
            "curl",
            "-fsSIL",
            "--retry",
            "3",
            "--retry-delay",
            "2",
            "--connect-timeout",
            "30",
            "--max-time",
            "60",
            url,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        detail = proc.stderr.strip() or f"curl exited with {proc.returncode}"
        raise RuntimeError(f"pinned {label} is not publicly downloadable at {url}: {detail}")

    # Follow redirect blocks: take the Content-Length from the final response.
    length: int | None = None
    for line in proc.stdout.splitlines():
        if line.lower().startswith("http/"):
            length = None
        elif line.lower().startswith("content-length:"):
            raw = line.split(":", 1)[1].strip()
            if raw.isdigit():
                length = int(raw)
    return length


class _StreamError(RuntimeError):
    def __init__(self, message: str, *, retryable: bool, retry_after: float | None = None) -> None:
        super().__init__(message)
        self.retryable = retryable
        self.retry_after = retry_after


def _parse_final_response_headers(raw: str) -> tuple[int | None, float | None]:
    status: int | None = None
    retry_after: float | None = None
    for line in raw.splitlines():
        low = line.lower()
        if low.startswith("http/"):
            parts = line.split()
            status = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else None
            retry_after = None
        elif low.startswith("retry-after:"):
            value = line.split(":", 1)[1].strip()
            if value.isdigit():
                retry_after = float(value)
            else:
                try:
                    dt = email.utils.parsedate_to_datetime(value)
                    if dt.tzinfo is None:
                        dt = dt.replace(tzinfo=datetime.timezone.utc)
                    delta = (dt - datetime.datetime.now(datetime.timezone.utc)).total_seconds()
                    retry_after = max(0.0, delta)
                except (TypeError, ValueError):
                    retry_after = None
    return status, retry_after


def _stream_once(url: str, max_time: int = 180) -> tuple[int, str]:
    # Never pass --retry to streaming curl: a mid-transfer retry appends fresh bytes
    # to the same stdout stream, corrupting the byte count and SHA-256. Retries are
    # handled per attempt in stream_verify so each retry starts with a fresh hash.
    fd, header_path = tempfile.mkstemp(prefix="mask-models-headers-", suffix=".txt")
    os.close(fd)
    try:
        proc = subprocess.Popen(
            [
                "curl",
                "-fsSL",
                "-D",
                header_path,
                "--connect-timeout",
                "30",
                "--max-time",
                str(max_time),
                url,
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert proc.stdout is not None and proc.stderr is not None

        digest = hashlib.sha256()
        actual_bytes = 0
        chunk_size = 8 << 20
        while True:
            chunk = proc.stdout.read(chunk_size)
            if not chunk:
                break
            actual_bytes += len(chunk)
            digest.update(chunk)

        stderr_text = proc.stderr.read().decode("utf-8", errors="replace").strip()
        returncode = proc.wait()
        if returncode != 0:
            raw_headers = pathlib.Path(header_path).read_text(encoding="latin-1", errors="replace")
            status, retry_after = _parse_final_response_headers(raw_headers)
            # Retry transport/partial errors (including non-zero curl exit after 2xx), 408, 429, and 5xx;
            # fail fast on permanent 4xx (e.g. 404).
            retryable = status is None or status < 400 or status in (408, 429) or status >= 500
            raise _StreamError(
                f"failed downloading {url}: {stderr_text or f'curl exited with {returncode}'}",
                retryable=retryable,
                retry_after=retry_after,
            )
        return actual_bytes, digest.hexdigest()
    finally:
        try:
            os.unlink(header_path)
        except OSError:
            pass


def attempt_seconds(expected_bytes: int) -> int:
    """How long one download of a file may take: 180 s, the mask models pack's, or longer for a larger file at 8 MiB a second."""
    return max(180, expected_bytes // (8 << 20))


# One file's worst case is three attempts of `attempt_seconds` and two waits of 30 s: 10 min for the mask models pack.
# `deadline` bounds every file together, so the whole check fits inside its job's timeout however many files there are.
def stream_verify(
    url: str,
    expected_bytes: int,
    expected_sha256: str,
    attempts: int = 3,
    retry_delay: float = 2.0,
    max_retry_delay: float = 30.0,
    max_time: int | None = None,
    label: str = "mask models pack",
    deadline: float | None = None,
) -> None:
    def remaining() -> float | None:
        return None if deadline is None else deadline - time.monotonic()

    def out_of_time() -> RuntimeError:
        return RuntimeError(f"ran out of time verifying the hosted {label} ({url})")

    head_len = head_content_length(url, label)
    if head_len is not None and head_len != expected_bytes:
        raise RuntimeError(
            f"hosted {label} Content-Length is {head_len} bytes, expected {expected_bytes} ({url})"
        )

    per_attempt = max_time if max_time is not None else attempt_seconds(expected_bytes)
    last_error: _StreamError | None = None
    for attempt in range(1, attempts + 1):
        left = remaining()
        if left is not None and left < 1:
            raise out_of_time()
        limit = per_attempt if left is None else max(1, min(per_attempt, int(left)))
        try:
            actual_bytes, actual_sha256 = _stream_once(url, max_time=limit)
            break
        except _StreamError as exc:
            last_error = exc
            if not exc.retryable or attempt >= attempts:
                raise
            backoff = retry_delay * (2 ** (attempt - 1))
            wait = exc.retry_after if exc.retry_after is not None else backoff
            wait = min(max(wait, retry_delay), max_retry_delay)
            left = remaining()
            if left is not None and left <= wait:
                raise out_of_time() from exc
            time.sleep(wait)
    else:
        assert last_error is not None
        raise last_error

    if actual_bytes != expected_bytes:
        raise RuntimeError(f"hosted {label} size is {actual_bytes} bytes, expected {expected_bytes} ({url})")
    if actual_sha256 != expected_sha256:
        raise RuntimeError(
            f"hosted {label} SHA-256 is {actual_sha256}, expected {expected_sha256} ({url})"
        )


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify the hosted model pack release assets against code pins.")
    parser.add_argument(
        "--repo-root",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parent.parent,
        help="Path to the Argent repository root.",
    )
    parser.add_argument(
        "--budget",
        type=float,
        default=600.0,
        help="Seconds every file together may take; the check fails when they are spent (default 600).",
    )
    args = parser.parse_args()

    deadline = time.monotonic() + args.budget
    try:
        url, expected_bytes, expected_sha256 = parse_pins(args.repo_root)
        assets = [Asset("mask models pack", url, expected_bytes, expected_sha256)] + parse_remove_pins(args.repo_root)
        for asset in assets:
            stream_verify(asset.url, asset.bytes, asset.sha256, label=asset.label, deadline=deadline)
            print(f"verified {asset.url}: {asset.bytes} bytes, sha256 {asset.sha256}", flush=True)
    except Exception as exc:
        print(f"::error::{exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
