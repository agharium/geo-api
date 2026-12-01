#!/usr/bin/env python3
import json
import os
import sys
import time
import urllib.error
import urllib.request

BASE = "http://127.0.0.1:8080/geo"


def internal_api_key():
    try:
        with open("/opt/geo-api/shared/.env", encoding="utf-8") as environment:
            for line in environment:
                key, separator, value = line.partition("=")
                if separator and key.strip() == "GEO_INTERNAL_API_KEY":
                    return value.strip().strip("\"'")
    except OSError:
        return ""
    return ""


def get_json(path, api_key):
    headers = {"Accept": "application/json"}
    if api_key:
        headers["X-API-Key"] = api_key
    request = urllib.request.Request(BASE + path, headers=headers)
    with urllib.request.urlopen(request, timeout=2) as response:
        if response.status != 200:
            raise RuntimeError(f"HTTP {response.status}")
        return json.load(response)


def validate(expected_commit):
    health = get_json("/health", "")
    if health.get("status") != "ok":
        raise RuntimeError("liveness endpoint did not return status ok")

    version = get_json("/version", "")
    if version.get("gitCommit") != expected_commit:
        raise RuntimeError("running Git commit does not match the activated release")

    dataset = get_json("/v1/version", "")
    if not dataset.get("datasetVersion") or not dataset.get("schemaVersion"):
        raise RuntimeError("dataset metadata is incomplete")

    countries = get_json("/v1/countries/search?q=Brazil&limit=1", internal_api_key())
    if not countries or countries[0].get("code") != "BR":
        raise RuntimeError("representative country search failed")


def main():
    expected_commit = sys.argv[1]
    last_error = "health check timed out"
    for attempt in range(20):
        try:
            validate(expected_commit)
            print(f"Health checks passed for release {expected_commit}.")
            return 0
        except (OSError, ValueError, RuntimeError, urllib.error.URLError, TimeoutError) as error:
            last_error = str(error)
            if attempt < 19:
                time.sleep(1)
    print(f"Health checks failed for release {expected_commit}: {last_error}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
