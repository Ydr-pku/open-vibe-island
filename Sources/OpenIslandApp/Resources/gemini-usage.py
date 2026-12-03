#!/usr/bin/env python3
"""Read Gemini quota and dated Antigravity usage on the execution host."""
import concurrent.futures
import datetime
import hashlib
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


def history(roots, visited=None):
    records, models, errors = [], {}, []
    if visited is None:
        visited = set()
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


def request(url, token, body, env=None):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers={
        "Authorization": "Bearer " + token, "Content-Type": "application/json",
        "User-Agent": "antigravity/hub/2.24.0 (aidev_client; os_type=darwin; arch=arm64; cl=963137146)",
    })
    if env:
        proxies = {}
        https_proxy = env.get("HTTPS_PROXY") or env.get("https_proxy")
        http_proxy = env.get("HTTP_PROXY") or env.get("http_proxy")
        if https_proxy:
            proxies["https"] = https_proxy
        if http_proxy:
            proxies["http"] = http_proxy
        if proxies:
            try:
                opener = urllib.request.build_opener(urllib.request.ProxyHandler(proxies))
                with opener.open(req, timeout=8) as response:
                    return json.load(response)
            except OSError:
                pass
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


def weekly(profile, env=None):
    try:
        token = json.loads((profile / "antigravity-oauth-token").read_text())["token"]
        expiry = iso_timestamp(token["expiry"])
        if expiry <= time.time():
            return [], "Antigravity sign-in expired. Start an Antigravity turn in T3 to refresh it."
        windows = []
        requested_at = time.time()
        call = (lambda url: request(url, token["access_token"], {}, env)) if env else (
            lambda url: request(url, token["access_token"], {}))
        for endpoint in ("daily-cloudcode-pa.googleapis.com", "cloudcode-pa.googleapis.com"):
            try:
                summary = call("https://" + endpoint + "/v1internal:retrieveUserQuotaSummary")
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
                models = call("https://" + endpoint + "/v1internal:fetchAvailableModels")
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


def account_id(profile, fallback):
    try:
        data = json.loads((profile / "antigravity-oauth-token").read_text())
        email = (data.get("id_token_email") or "").strip().lower()
        if email:
            return hashlib.sha256(email.encode("utf-8")).hexdigest()[:16]
    except (OSError, ValueError, TypeError, AttributeError):
        pass
    return fallback


def discover_profiles(home):
    providers_root = home / ".t3/userdata/providers/antigravity"
    default_hash = hashlib.sha256(b"antigravity").hexdigest()
    provider_instances = {}
    settings_path = home / ".t3/userdata/settings.json"
    if settings_path.exists():
        try:
            raw_instances = json.loads(settings_path.read_text()).get("providerInstances")
            if isinstance(raw_instances, dict):
                provider_instances = raw_instances
        except (OSError, ValueError, TypeError):
            pass

    cache_meta = {}
    caches_dir = home / ".t3/caches"
    if caches_dir.exists():
        for cache_file in sorted(caches_dir.glob("*.json")):
            if not cache_file.is_file():
                continue
            digest = hashlib.sha256(cache_file.stem.encode("utf-8")).hexdigest()
            try:
                display_name = (json.loads(cache_file.read_text()).get("displayName") or "").strip()
            except (OSError, ValueError, TypeError, AttributeError):
                display_name = ""
            cache_meta[digest] = (cache_file.stem, display_name)

    discovered, seen, disabled = [], set(), set()

    def add_profile(instance_id, display_name, profile_dir, env):
        resolved = profile_dir.resolve()
        if resolved in seen or resolved in disabled:
            return
        seen.add(resolved)
        discovered.append((instance_id, display_name, profile_dir, env))

    if "antigravity" not in provider_instances:
        default_profile = providers_root / default_hash / "antigravity-acp"
        if default_profile.exists():
            add_profile("antigravity", "Antigravity", default_profile, {})

    for instance_id, config in provider_instances.items():
        if not isinstance(config, dict) or config.get("driver") != "antigravity":
            continue
        digest = hashlib.sha256(instance_id.encode("utf-8")).hexdigest()
        profile_dir = providers_root / digest / "antigravity-acp"
        if config.get("enabled", True) is False:
            if profile_dir.exists():
                disabled.add(profile_dir.resolve())
            continue
        if not profile_dir.exists():
            continue
        default_name = "Antigravity" if instance_id == "antigravity" else instance_id
        display_name = (config.get("displayName") or "").strip() or default_name
        env = {
            item["name"]: item["value"]
            for item in (config.get("environment") or [])
            if isinstance(item, dict) and isinstance(item.get("name"), str) and isinstance(item.get("value"), str)
        }
        add_profile(instance_id, display_name, profile_dir, env)

    if providers_root.exists():
        def sort_key(path):
            try:
                stat = path.parent.stat()
                created = getattr(stat, "st_birthtime", stat.st_mtime)
            except OSError:
                created = 0
            return (0 if path.parent.name == default_hash else 1, created, path.parent.name)

        for profile_dir in sorted(providers_root.glob("*/antigravity-acp"), key=sort_key):
            digest = profile_dir.parent.name
            if digest == default_hash:
                instance_id, display_name = "antigravity", "Antigravity"
            elif digest in cache_meta:
                instance_id, cached_name = cache_meta[digest]
                display_name = cached_name or instance_id
            else:
                instance_id, display_name = digest[:12], "Antigravity"
            add_profile(instance_id, display_name, profile_dir, {})

    return discovered


def collect(home=None, extra_data_dirs=None):
    home = home or Path.home()
    profiles = discover_profiles(home)
    standalone_roots = [home / ".gemini" / name for name in ("antigravity", "antigravity-cli", "antigravity-ide", "antigravity-backup")]
    standalone_roots.append(home / ".config/antigravity")
    raw_extra = extra_data_dirs if extra_data_dirs is not None else os.environ.get("ANTIGRAVITY_DATA_DIR", "")
    if raw_extra:
        standalone_roots.extend(Path(p.strip()).expanduser() for p in raw_extra.split(",") if p.strip())

    visited = set()
    all_records, all_errors, all_windows = [], [], []
    history_complete = True
    providers_out = []

    if not profiles:
        records, errors = history(standalone_roots, visited)
        all_records.extend(records)
        all_errors.extend(errors)
        history_complete = not errors
        all_errors.append("No T3 Antigravity profile was found on this machine.")
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            quota_results = list(pool.map(lambda item: weekly(item[2], item[3]), profiles))
        for index, ((instance_id, display_name, profile_dir, _), (windows, quota_error)) in enumerate(zip(profiles, quota_results)):
            roots = [profile_dir] + (standalone_roots if index == 0 else [])
            records, hist_errors = history(roots, visited)
            provider_errors = list(hist_errors)
            if quota_error:
                provider_errors.append(quota_error)
            if hist_errors:
                history_complete = False
            all_records.extend(records)
            all_errors.extend(provider_errors)
            all_windows.extend(windows)
            providers_out.append({
                "id": instance_id,
                "name": display_name,
                "accountID": account_id(profile_dir, instance_id),
                "records": records,
                "weekly": min(windows, key=lambda w: w["remaining"]) if windows else None,
                "errors": sorted(set(provider_errors)),
                "historyComplete": not hist_errors,
            })

    return {
        "providers": providers_out,
        "records": all_records,
        "weekly": min(all_windows, key=lambda w: w["remaining"]) if all_windows else None,
        "errors": sorted(set(all_errors)),
        "historyComplete": history_complete,
        "capturedAt": time.time(),
    }


def main():
    print(json.dumps(collect()))


if __name__ == "__main__":
    main()
