#!/usr/bin/env python3
"""Move the bundle's SearXNG pin to SearXNG's newest release on Docker Hub."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime
import http.client
import json
from pathlib import Path
import re
import sys
import time
from typing import Any
import urllib.error
import urllib.request

from compose_pins import parse_reference, service_images, version_key
from image_pipeline import DIGEST_RE, REGISTRY_ATTEMPTS, REGISTRY_RETRY_DELAY


SERVICE = "searxng"
REPOSITORY = "searxng/searxng"
TAGS_URL = (
    "https://hub.docker.com/v2/repositories/searxng/searxng/tags"
    "?page_size=100&ordering=last_updated"
)
USER_AGENT = "odysseusai-searxng-pin/1 (+https://github.com/netspeedy/odysseusai)"
RELEASE_TAG_RE = re.compile(r"^\d{4}\.\d{1,2}\.\d{1,2}-[0-9a-f]+$")
INDEX_MEDIA_TYPES = frozenset(
    {
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
    }
)


@dataclass(frozen=True)
class Release:
    """A SearXNG release tag as Docker Hub lists it."""

    tag: str
    digest: str
    media_type: str
    pushed: datetime

    @property
    def date(self) -> tuple[int, ...]:
        """The build date from the tag, such as (2026, 12, 6)."""
        return version_key(self.tag) or ()

    @property
    def order(self) -> tuple[tuple[int, ...], datetime]:
        """Newest by build date, then by push time for builds on the same date."""
        return self.date, self.pushed


def releases(results: list[dict[str, Any]]) -> list[Release]:
    """Return the release tags in a Docker Hub tag listing, ignoring every other tag."""
    found = []
    for result in results:
        tag = result.get("name", "")
        if not RELEASE_TAG_RE.fullmatch(tag):
            continue
        pushed = result.get("tag_last_pushed") or result.get("last_updated")
        if not pushed:
            raise ValueError(f"Docker Hub gives no push time for {tag}")
        found.append(
            Release(
                tag=tag,
                digest=result.get("digest") or "",
                media_type=result.get("media_type") or "",
                pushed=datetime.fromisoformat(pushed),
            )
        )
    return found


def pin_move(results: list[dict[str, Any]], current_tag: str | None) -> Release | None:
    """Return the release to move the pin to, or None when the pin is as new.

    The pin only moves forward. A pin listed in results moves to a release
    ordered after it, so to a later build of the same date as well; one that
    has dropped out of the listing moves only to a later date.
    """
    candidates = releases(results)
    if not candidates:
        raise LookupError("Docker Hub lists no SearXNG release tag")
    newest = max(candidates, key=lambda release: release.order)
    if newest.tag == current_tag:
        return None
    current_date = version_key(current_tag)
    if current_date is not None:
        current = next((r for r in candidates if r.tag == current_tag), None)
        if current is not None and current.order >= newest.order:
            return None
        if current is None and current_date >= newest.date:
            return None
    if not DIGEST_RE.fullmatch(newest.digest):
        raise ValueError(f"Docker Hub gives no usable digest for {newest.tag}: {newest.digest!r}")
    # The pin is the multi-platform index, never one platform's image.
    if newest.media_type not in INDEX_MEDIA_TYPES:
        raise ValueError(f"{newest.tag} is not a multi-platform index: {newest.media_type!r}")
    return newest


def current_image(text: str) -> str:
    """Return the searxng service's image reference, refusing anything but SearXNG's."""
    images = service_images(text)
    if SERVICE not in images:
        raise ValueError(f"No {SERVICE} service image in the Compose file")
    image = images[SERVICE][1]
    reference = parse_reference(image)
    if reference is None or reference.repository != REPOSITORY:
        raise ValueError(f"The {SERVICE} service doesn't pin {REPOSITORY}: {image}")
    return image


def pinned(image: str, release: Release) -> str:
    """Return image pinned to release, written with the same repository name."""
    name = image.partition("@")[0]
    if name.rfind(":") > name.rfind("/"):
        name = name[: name.rfind(":")]
    return f"{name}:{release.tag}@{release.digest}"


def rewrite(text: str, release: Release) -> str:
    """Return Compose text with the searxng service pinned to release."""
    number, image = service_images(text)[SERVICE]
    lines = text.splitlines(keepends=True)
    lines[number] = lines[number].replace(image, pinned(image, release), 1)
    return "".join(lines)


def fetch_tags(url: str = TAGS_URL) -> list[dict[str, Any]]:
    """Read Docker Hub's newest tags, retrying rate limits, server errors and network failures."""
    request = urllib.request.Request(
        url, headers={"Accept": "application/json", "User-Agent": USER_AGENT}
    )
    for attempt in range(1, REGISTRY_ATTEMPTS + 1):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                payload = json.load(response)
        except urllib.error.HTTPError as error:
            if error.code != 429 and error.code < 500:
                raise RuntimeError(
                    f"Docker Hub refused the tag lookup: HTTP {error.code}"
                ) from error
            message = f"HTTP {error.code}"
        except (OSError, http.client.HTTPException, ValueError) as error:
            message = str(error) or type(error).__name__
        else:
            results = payload.get("results") if isinstance(payload, dict) else None
            if not isinstance(results, list):
                raise RuntimeError("Docker Hub's tag listing has no results list")
            return results
        if attempt == REGISTRY_ATTEMPTS:
            raise RuntimeError(
                f"Docker Hub tag lookup failed after {attempt} attempts: {message}"
            )
        print(f"Docker Hub tag lookup failed (attempt {attempt}), retrying: {message}")
        time.sleep(REGISTRY_RETRY_DELAY * attempt)
    raise AssertionError("unreachable")


def parse_args() -> argparse.Namespace:
    """Parse command-line arguments."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compose", type=Path, help="the docker-compose.yml to update")
    return parser.parse_args()


def main() -> None:
    """Update the Compose file in place and say what changed."""
    args = parse_args()
    try:
        text = args.compose.read_text(encoding="utf-8")
        image = current_image(text)
        current_tag = parse_reference(image).tag
        release = pin_move(fetch_tags(), current_tag)
    except (LookupError, RuntimeError, ValueError) as error:
        sys.exit(f"Unable to check the SearXNG pin: {error}")
    if release is None:
        print(f"SearXNG stays at {current_tag}: Docker Hub has no newer release")
        return
    args.compose.write_text(rewrite(text, release), encoding="utf-8")
    print(f"Moved SearXNG from {image} to {pinned(image, release)}")


if __name__ == "__main__":
    main()
