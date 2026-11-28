#!/usr/bin/env python3
"""Read Gemini quota and dated Antigravity usage on the execution host."""
import concurrent.futures
import datetime
import json
import math
import os
import re
from pathlib import Path
import sqlite3
import time
import urllib.request


def iso_timestamp(raw):
    # Go's RFC3339Nano output omits trailing zeroes. Python 3.9 (macOS)
    # accepts only 3/6 fractional digits; normalize before parsing.
    normalized = re.sub(r"\.(\d+)(?=Z|[+-]\d{2}:\d{2}|$)",
                        lambda match: "." + match.group(1)[:6].ljust(6, "0"), raw)
    return datetime.datetime.fromisoformat(normalized.replace("Z", "+00:00")).timestamp()


def fields(data):
    result = {}
    offset = 0

    def varint():
        nonlocal offset
        value = 0
        for shift in range(0, 70, 7):
            byte = data[offset]
            offset += 1
            value |= (byte & 127) << shift
            if byte < 128:
                return value
        raise ValueError("Invalid protobuf integer")

    while offset < len(data):
        tag = varint()
        number, wire = tag >> 3, tag & 7
        if not number:
            raise ValueError("Invalid protobuf field")
        if wire == 0:
            value = varint()
        elif wire in (1, 2, 5):
            size = varint() if wire == 2 else (8 if wire == 1 else 4)
            value = data[offset:offset + size]
            offset += size
            if len(value) != size:
                raise ValueError("Truncated protobuf")
            if wire != 2:
                continue
        else:
            raise ValueError("Unsupported protobuf field")
        result.setdefault(number, []).append(value)
    return result


def value(message, key, default=None):
    return next(iter(message.get(key, [])), default)


def nested(message, key):
    return fields(value(message, key, b""))


def text(message, key):
    data = value(message, key, b"")
    return data.decode("utf-8") if isinstance(data, bytes) else ""


def stamp(message):
    seconds = value(message, 1, 0)
    return seconds + value(message, 2, 0) / 1e9 if seconds else None


def connect_readonly(path):
    try:
        connection = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=1)
        connection.execute("select 1 from sqlite_master limit 1").fetchall()
        return connection
    except sqlite3.OperationalError:
        # Closed WAL databases without -shm/-wal sidecars reject mode=ro when
        # creating -shm is disallowed or contended; immutable=1 reads the file as-is.
        if (path.parent / (path.name + "-wal")).exists():
            raise
        connection = sqlite3.connect(path.as_uri() + "?immutable=1", uri=True, timeout=1)
        connection.execute("select 1 from sqlite_master limit 1").fetchall()
        return connection


def candidates(path):
    connection = connect_readonly(path)
    try:
        tables = {row[0] for row in connection.execute("select name from sqlite_master where type='table'")}
        for table, column, step in (("steps", "metadata", True), ("gen_metadata", "data", False)):
            if table not in tables:
                continue
            for index, blob in connection.execute("select idx, " + column + " from " + table):
                if blob is None:
                    continue
                root = fields(blob)
                data = root if step else nested(root, 1)
                model = nested(data, 24) if step else data
                name = text(model, 12 if step else 19) or text(model, 8 if step else 21)
                model_id = value(model, 1 if step else 3, 0)
                at = (stamp(nested(data, 8)) or stamp(nested(data, 1))) if step else stamp(nested(nested(data, 9), 4))
                usages = list(data.get(9 if step else 4, []))
                for retry in data.get(28 if step else 17, []):
                    usages.extend(fields(retry).get(2, []))
                for ordinal, raw in enumerate(usages):
                    usage = fields(raw)
                    keys = [str(k) + ":" + text(usage, k) for k in (11, 12, 7) if text(usage, k)]
                    tokens = sum(value(usage, k, 0) for k in (2, 5, 4))
                    tokens += max(value(usage, 3, 0), value(usage, 9, 0) + value(usage, 10, 0))
                    yield {
                        "model": name.lower(), "modelID": value(usage, 1, model_id),
                        "at": at, "tokens": tokens, "keys": keys,
                        "fallback": (path.stem, table, index, ordinal),
                    }
    finally:
        connection.close()


def history(roots):
    records, models, errors, visited = [], {}, [], set()
    for root in roots:
        if not root.exists():
            continue
        for path in sorted(root.rglob("*.db")):
            if path.name == "conversation_summaries.db" or not path.is_file():
                continue
            path = path.resolve()
            if path in visited:
                continue
            visited.add(path)
            try:
                for record in candidates(path):
                    records.append(record)
                    if record["model"].startswith(("gemini", "claude", "gpt")):
                        models.setdefault(record["modelID"], set()).add(record["model"])
            except (sqlite3.Error, OSError, ValueError, IndexError, UnicodeError):
                errors.append("Some Antigravity history could not be read.")
    # Request identities join step/generation rows and copied databases.
    groups, identities = [], {}
    for record in records:
        keys = record["keys"] or [record["fallback"]]
        matches = {identities[k] for k in keys if k in identities}
        group = min(matches) if matches else len(groups)
        if not matches:
            groups.append([])
        for other in matches - {group}:
            groups[group].extend(groups[other])
            groups[other] = []
            for key in identities:
                if identities[key] == other:
                    identities[key] = group
        groups[group].append(record)
        for key in keys:
            identities[key] = group
    output = []
    for group in groups:
        if not group:
            continue
        record = max(group, key=lambda r: (r["at"] is not None, r["tokens"]))
        named = next((r["model"] for r in group if r["model"]), "")
        model = named
        learned = models.get(record["modelID"], set())
        if not model and len(learned) == 1:
            model = next(iter(learned))
        if not model.startswith("gemini") or record["at"] is None:
            continue
        if time.time() - 31 * 86400 <= record["at"] <= time.time():
            output.append({"timestamp": record["at"], "tokens": record["tokens"]})
    return output, list(set(errors))


def request(url, token, body):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers={
        "Authorization": "Bearer " + token, "Content-Type": "application/json",
        "User-Agent": "antigravity/hub/2.24.0 (aidev_client; os_type=darwin; arch=arm64; cl=963137146)",
    })
    with urllib.request.urlopen(req, timeout=8) as response:
        return json.load(response)


def weekly_window(quota, requested_at):
    fraction = quota.get("remainingFraction")
    if isinstance(fraction, bool) or not isinstance(fraction, (int, float)) or not math.isfinite(fraction) or not 0 <= fraction <= 1:
        return None
    reset = quota.get("resetTime")
    if reset:
        try:
            at = iso_timestamp(reset)
            # Full buckets can contain a synthetic now+7d rather than an active reset.
            if fraction == 1 and not quota.get("description") and abs(at - requested_at - 7 * 86400) <= 60:
                reset = None
        except (ValueError, TypeError, AttributeError):
            reset = None
    return {"remaining": fraction * 100, "resetsAt": reset}


def weekly(profile):
    try:
        token = json.loads((profile / "antigravity-oauth-token").read_text())["token"]
        expiry = iso_timestamp(token["expiry"])
        if expiry <= time.time():
            return [], "Antigravity sign-in expired. Start an Antigravity turn in T3 to refresh it."
        windows = []
        requested_at = time.time()
        for endpoint in ("daily-cloudcode-pa.googleapis.com", "cloudcode-pa.googleapis.com"):
            try:
                summary = request("https://" + endpoint + "/v1internal:retrieveUserQuotaSummary", token["access_token"], {})
                groups = summary.get("groups") or []
                if not any(group.get("buckets") for group in groups):
                    groups = [{"buckets": summary.get("buckets") or []}]
                for group in groups:
                    for bucket in group.get("buckets") or []:
                        if not bucket.get("disabled") and bucket.get("window") == "weekly" and bucket.get("bucketId", "").startswith("gemini-"):
                            window = weekly_window(bucket, requested_at)
                            if window:
                                windows.append(window)
                if windows:
                    return windows, None
                models = request("https://" + endpoint + "/v1internal:fetchAvailableModels", token["access_token"], {})
                for name, model in models.get("models", {}).items():
                    quota = model.get("weeklyQuotaInfo") or {}
                    window = weekly_window(quota, requested_at)
                    if name.startswith("gemini-") and window:
                        windows.append(window)
                if windows:
                    return windows, None
            except (OSError, ValueError, TypeError, AttributeError):
                continue
        return [], "Gemini weekly quota is unavailable."
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return [], "Antigravity sign-in is unavailable."


def main():
    home = Path.home()
    profiles = sorted((home / ".t3/userdata/providers/antigravity").glob("*/antigravity-acp"))
    roots = profiles + [home / ".gemini" / name for name in ("antigravity", "antigravity-cli", "antigravity-ide", "antigravity-backup")]
    roots.append(home / ".config/antigravity")
    if os.environ.get("ANTIGRAVITY_DATA_DIR"):
        roots.extend(Path(p.strip()).expanduser() for p in os.environ["ANTIGRAVITY_DATA_DIR"].split(",") if p.strip())
    records, errors = history(roots)
    history_complete = not errors
    windows = []
    if not profiles:
        errors.append("No T3 Antigravity profile was found on this machine.")
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        for result, error in pool.map(weekly, profiles):
            windows.extend(result)
            if error:
                errors.append(error)
    print(json.dumps({"records": records, "weekly": min(windows, key=lambda w: w["remaining"]) if windows else None,
                      "errors": sorted(set(errors)), "historyComplete": history_complete, "capturedAt": time.time()}))


if __name__ == "__main__":
    main()
