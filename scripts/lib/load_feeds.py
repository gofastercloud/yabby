#!/usr/bin/env python3
"""Shared feed-loading helper for yabby scripts.

Reads ~/.yabby/feeds.json (runtime) with fallback to configs/feeds.json
(repo default). Filters by category, tier, or enabled status.

CLI usage (from bash scripts):
    uv run python scripts/lib/load-feeds.py --category security --tier digest
    uv run python scripts/lib/load-feeds.py --tier immediate
    uv run python scripts/lib/load-feeds.py --all
    uv run python scripts/lib/load-feeds.py cache-articles

Output: one "name<TAB>url" per line (for easy consumption by bash), or
JSON with --json flag.

cache-articles subcommand: fetches all enabled feeds and writes articles
to ~/.yabby/feed-cache/YYYY-MM-DD.json, respecting each feed's
poll_interval via a last-polled state file.
"""

import argparse
import datetime
import json
import os
import sys
import tempfile
import unicodedata
import urllib.request
import re
import xml.etree.ElementTree as ET


def _find_feeds_file():
    runtime = os.path.expanduser("~/.yabby/feeds.json")
    if os.path.isfile(runtime):
        return runtime
    script_dir = os.path.dirname(os.path.abspath(__file__))
    repo_default = os.path.join(script_dir, "..", "..", "configs", "feeds.json")
    repo_default = os.path.normpath(repo_default)
    if os.path.isfile(repo_default):
        return repo_default
    return None


def load_feeds(category=None, tier=None, enabled_only=True):
    path = _find_feeds_file()
    if not path:
        print("ERROR: feeds.json not found", file=sys.stderr)
        sys.exit(1)

    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)

    feeds = data.get("feeds", [])

    if enabled_only:
        feeds = [f for f in feeds if f.get("enabled", True)]
    if category:
        cats = set(category.split(","))
        feeds = [f for f in feeds if f.get("category") in cats]
    if tier:
        tiers = set(tier.split(","))
        feeds = [f for f in feeds if f.get("tier") in tiers]

    return feeds


# ── cache-articles helpers ───────────────────────────────────────────────────

_POLL_INTERVAL_SECONDS = {
    "30m": 1800,
    "4h": 14400,
    "12h": 43200,
    "daily": 86400,
}

NS_ATOM = "http://www.w3.org/2005/Atom"

DATE_FORMATS = [
    "%a, %d %b %Y %H:%M:%S %z",
    "%a, %d %b %Y %H:%M:%S GMT",
    "%Y-%m-%dT%H:%M:%SZ",
    "%Y-%m-%dT%H:%M:%S%z",
    "%Y-%m-%dT%H:%M:%S.%f%z",
    "%Y-%m-%dT%H:%M:%S",
]

USER_AGENT = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
    "AppleWebKit/537.36 (KHTML, like Gecko) "
    "Chrome/124.0.0.0 Safari/537.36 "
    "yabby-FeedCache/1.0"
)


def _parse_date(s):
    if not s:
        return None
    s = s.strip().replace(" GMT", " +0000")
    for fmt in DATE_FORMATS:
        try:
            dt = datetime.datetime.strptime(s, fmt)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=datetime.timezone.utc)
            return dt
        except ValueError:
            continue
    return None


def _sanitise(text):
    if not text:
        return ""
    text = unicodedata.normalize("NFC", str(text))
    text = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", text)
    return text.strip()


def _fetch(url, timeout=15):
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def _load_poll_state(state_path):
    if os.path.isfile(state_path):
        try:
            with open(state_path, "r", encoding="utf-8") as fh:
                return json.load(fh)
        except Exception:
            pass
    return {}


def _save_poll_state(state_path, state):
    tmp_fd, tmp_path = tempfile.mkstemp(
        dir=os.path.dirname(state_path), suffix=".tmp"
    )
    try:
        with os.fdopen(tmp_fd, "w", encoding="utf-8") as fh:
            json.dump(state, fh, ensure_ascii=False, indent=2)
        os.replace(tmp_path, state_path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def _should_poll(feed, poll_state, now_ts):
    url = feed["url"]
    interval_str = feed.get("poll_interval", "4h")
    interval_secs = _POLL_INTERVAL_SECONDS.get(interval_str, 14400)
    last_polled = poll_state.get(url, 0)
    return (now_ts - last_polled) >= interval_secs


def _parse_feed_xml(raw, cutoff):
    root = ET.fromstring(raw)
    tag = root.tag
    items = []

    if "feed" in tag.lower() or NS_ATOM in tag:
        ns = {"a": NS_ATOM}
        entries = root.findall("a:entry", ns) or root.findall("entry")
        for entry in entries:
            title_el = entry.find("a:title", ns) or entry.find("title")
            title = _sanitise(title_el.text if title_el is not None else "")
            link_el = entry.find("a:link", ns) or entry.find("link")
            link = ""
            if link_el is not None:
                link = (link_el.get("href") or link_el.text or "").strip()
            date_el = (
                entry.find("a:updated", ns)
                or entry.find("updated")
                or entry.find("a:published", ns)
                or entry.find("published")
            )
            pub_date = _parse_date(
                date_el.text if date_el is not None else None
            )
            if pub_date and pub_date < cutoff:
                continue
            if not title or not link:
                continue
            items.append({"date": pub_date, "title": title, "url": link})
    else:
        channel = root.find("channel") or root
        for item in channel.findall("item"):
            title_el = item.find("title")
            title = _sanitise(title_el.text if title_el is not None else "")
            link_el = item.find("link")
            link = _sanitise(link_el.text if link_el is not None else "")
            date_el = item.find("pubDate")
            pub_date = _parse_date(
                date_el.text if date_el is not None else None
            )
            if pub_date and pub_date < cutoff:
                continue
            if not title or not link:
                continue
            items.append({"date": pub_date, "title": title, "url": link})

    items.sort(
        key=lambda x: x["date"]
        or datetime.datetime.min.replace(tzinfo=datetime.timezone.utc),
        reverse=True,
    )
    return items[:10]


def cache_articles():
    cache_dir = os.path.expanduser("~/.yabby/feed-cache")
    os.makedirs(cache_dir, exist_ok=True)
    state_dir = os.path.expanduser("~/.yabby")
    poll_state_path = os.path.join(state_dir, "feed-poll-state.json")

    now = datetime.datetime.now(datetime.timezone.utc)
    now_ts = now.timestamp()
    cutoff = now - datetime.timedelta(hours=72)
    today_str = now.strftime("%Y-%m-%d")
    cache_file = os.path.join(cache_dir, f"{today_str}.json")

    poll_state = _load_poll_state(poll_state_path)
    feeds = load_feeds(enabled_only=True)

    # Load existing cache for today
    existing = {}
    if os.path.isfile(cache_file):
        try:
            with open(cache_file, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            for art in data.get("articles", []):
                if art.get("url"):
                    existing[art["url"]] = art
        except Exception:
            existing = {}

    polled = 0
    skipped = 0
    new_articles = 0

    for feed in feeds:
        if not _should_poll(feed, poll_state, now_ts):
            skipped += 1
            continue
        try:
            raw = _fetch(feed["url"])
            items = _parse_feed_xml(raw, cutoff)
            for item in items:
                url = item["url"]
                if url not in existing:
                    new_articles += 1
                existing[url] = {
                    "source": feed["name"],
                    "title": item["title"],
                    "url": url,
                    "published": item["date"].isoformat()
                    if item["date"]
                    else "",
                }
            poll_state[feed["url"]] = now_ts
            polled += 1
        except Exception as exc:
            print(f"  WARN [{feed['name']}]: {exc}", file=sys.stderr)
            continue

    # Write cache atomically
    merged = sorted(
        existing.values(),
        key=lambda x: x.get("published", ""),
        reverse=True,
    )
    cache_data = {"date": today_str, "articles": merged}
    tmp_fd, tmp_path = tempfile.mkstemp(dir=cache_dir, suffix=".tmp")
    try:
        with os.fdopen(tmp_fd, "w", encoding="utf-8") as fh:
            json.dump(cache_data, fh, ensure_ascii=False, indent=2)
        os.replace(tmp_path, cache_file)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise

    _save_poll_state(poll_state_path, poll_state)

    # Purge cache files older than 90 days
    cutoff_fname = (now - datetime.timedelta(days=90)).strftime("%Y-%m-%d")
    purged = 0
    for fname in os.listdir(cache_dir):
        if fname.endswith(".json") and fname < cutoff_fname + ".json":
            try:
                os.remove(os.path.join(cache_dir, fname))
                purged += 1
            except OSError:
                pass

    print(
        f"Polled {polled} feeds ({skipped} skipped, within interval). "
        f"{new_articles} new articles. "
        f"Cache: {len(merged)} total in {cache_file}."
        + (f" Purged {purged} old cache files." if purged else "")
    )


def main():
    parser = argparse.ArgumentParser(description="yabby feed loader")
    sub = parser.add_subparsers(dest="command")

    # Default: list feeds
    parser.add_argument("--category", help="Filter by category (comma-separated)")
    parser.add_argument("--tier", help="Filter by tier (comma-separated)")
    parser.add_argument("--all", action="store_true", help="Include disabled feeds")
    parser.add_argument("--json", action="store_true", help="Output as JSON array")

    # cache-articles subcommand
    sub.add_parser(
        "cache-articles",
        help="Fetch enabled feeds and write to feed-cache",
    )

    args = parser.parse_args()

    if args.command == "cache-articles":
        cache_articles()
        return

    feeds = load_feeds(
        category=args.category,
        tier=args.tier,
        enabled_only=not args.all,
    )

    if args.json:
        json.dump(feeds, sys.stdout, ensure_ascii=False, indent=2)
        print()
    else:
        for f in feeds:
            print(f"{f['name']}\t{f['url']}")


if __name__ == "__main__":
    main()
