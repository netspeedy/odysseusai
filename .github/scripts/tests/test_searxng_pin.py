"""Tests for moving the bundle's SearXNG pin to its newest release."""

from pathlib import Path
import sys
import unittest


SCRIPTS_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS_DIR))

from searxng_pin import current_image, pin_move, rewrite  # noqa: E402


INDEX = "application/vnd.oci.image.index.v1+json"


def tag(name: str, pushed: str, digest: str = "a", media_type: str = INDEX) -> dict:
    return {
        "name": name,
        "digest": "sha256:" + digest * 64 if len(digest) == 1 else digest,
        "media_type": media_type,
        "tag_last_pushed": pushed,
    }


# Docker Hub's newest-first listing as it stood on 20 December 2026, trimmed.
LISTING = [
    tag("latest", "2026-12-19T15:41:38.859949Z", "f"),
    tag("2026.12.19-d32e8c0b9", "2026-12-19T15:41:36.11776Z", "f"),
    tag("2026.12.19-5dededd83", "2026-12-19T15:38:19.949389Z", "e"),
    tag("2026.12.18-d370bd309", "2026-12-18T18:24:33.423918Z", "d"),
    tag("2026.12.6-410179429", "2026-12-06T16:20:35.615994Z", "c"),
    tag("2026.12.6-760026281", "2026-12-06T07:58:29.911997Z", "b"),
]


def compose(searxng: str) -> str:
    return (
        "services:\n"
        "  odysseus:\n"
        "    image: ghcr.io/netspeedy/odysseusai:${ODYSSEUS_IMAGE_TAG:-latest}\n"
        "\n"
        "  searxng:\n"
        "    # Pinned by tag and digest.\n"
        f"    image: {searxng}\n"
        "    restart: unless-stopped\n"
        "\n"
        "  ntfy:\n"
        "    image: docker.io/binwiederhier/ntfy:v2.38.4@sha256:" + "9" * 64 + "\n"
    )


class SelectionTests(unittest.TestCase):
    def test_moves_off_an_all_digit_tag_to_a_later_date(self) -> None:
        release = pin_move(LISTING, "2026.12.6-760026281")

        self.assertEqual(release.tag, "2026.12.19-d32e8c0b9")
        self.assertEqual(release.digest, "sha256:" + "f" * 64)

    def test_dates_compare_as_numbers(self) -> None:
        listing = [
            tag("2026.12.6-aaaaaaaaa", "2026-12-06T08:00:00Z"),
            tag("2026.12.19-bbbbbbbbb", "2026-12-19T08:00:00Z"),
            tag("2026.9.30-ccccccccc", "2026-12-20T08:00:00Z"),
        ]

        self.assertEqual(pin_move(listing, "2026.9.1-ddddddddd").tag, "2026.12.19-bbbbbbbbb")

    def test_only_release_tags_count(self) -> None:
        listing = [
            tag("latest", "2026-12-21T00:00:00Z"),
            tag("2026.12.21", "2026-12-21T00:00:00Z"),
            tag("2026.12.21-test", "2026-12-21T00:00:00Z"),
            tag("2026.12.21-ABCDEF123", "2026-12-21T00:00:00Z"),
            tag("2026.12.20-123456789", "2026-12-20T00:00:00Z"),
        ]

        self.assertEqual(pin_move(listing, "2026.12.6-760026281").tag, "2026.12.20-123456789")

    def test_same_date_builds_go_by_push_time(self) -> None:
        self.assertEqual(pin_move(LISTING, "2026.12.19-5dededd83").tag, "2026.12.19-d32e8c0b9")
        self.assertEqual(
            pin_move(list(reversed(LISTING)), "2026.12.18-d370bd309").tag,
            "2026.12.19-d32e8c0b9",
        )

    def test_never_moves_backwards(self) -> None:
        self.assertIsNone(pin_move(LISTING, "2026.12.19-d32e8c0b9"))
        # A pin that has dropped off the listing keeps its date.
        self.assertIsNone(pin_move(LISTING, "2026.12.20-0a1b2c3d4"))
        self.assertIsNone(pin_move(LISTING, "2026.12.19-0a1b2c3d4"))

    def test_refuses_what_it_cannot_pin(self) -> None:
        with self.assertRaises(LookupError):
            pin_move([tag("latest", "2026-12-19T15:41:38Z")], "2026.12.6-760026281")
        with self.assertRaises(ValueError):
            pin_move([tag("2026.12.19-d32e8c0b9", "2026-12-19T15:41:36Z", "")], None)
        with self.assertRaises(ValueError):
            pin_move(
                [
                    tag(
                        "2026.12.19-d32e8c0b9",
                        "2026-12-19T15:41:36Z",
                        media_type="application/vnd.oci.image.manifest.v1+json",
                    )
                ],
                None,
            )


class RewriteTests(unittest.TestCase):
    def test_rewrites_only_the_searxng_image(self) -> None:
        old = "docker.io/searxng/searxng:2026.12.6-760026281@sha256:" + "b" * 64
        new = "docker.io/searxng/searxng:2026.12.19-d32e8c0b9@sha256:" + "f" * 64
        release = pin_move(LISTING, "2026.12.6-760026281")

        self.assertEqual(rewrite(compose(old), release), compose(new))

    def test_keeps_the_reference_style(self) -> None:
        release = pin_move(LISTING, None)

        self.assertEqual(
            rewrite(compose("searxng/searxng:2026.12.6-760026281"), release),
            compose("searxng/searxng:2026.12.19-d32e8c0b9@sha256:" + "f" * 64),
        )

    def test_refuses_another_image(self) -> None:
        with self.assertRaises(ValueError):
            current_image(compose("docker.io/other/searxng:2026.12.6-760026281"))
        with self.assertRaises(ValueError):
            current_image(compose("${SEARXNG_IMAGE:-searxng/searxng:latest}"))


if __name__ == "__main__":
    unittest.main()
