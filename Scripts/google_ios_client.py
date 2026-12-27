"""Read just the public iOS OAuth client ID for the Debug simulator launcher."""

import os
import plistlib
import re
import sys
from pathlib import Path


def read_config(path):
    try:
        with path.open("rb") as stream:
            data = stream.read(65537)
    except FileNotFoundError:
        return None
    except OSError:
        raise ValueError(f"Cannot read {path.name}.") from None
    if len(data) > 65536:
        raise ValueError(f"Unexpectedly large {path.name}.")
    return data


def client_id(config, env, bundle):
    """An invalid higher-priority source must never silently select a different client."""
    source = "RYTIVO_GOOGLE_CLIENT_ID"
    if source in env:
        value = env[source]
    else:
        source = "google-ios-client-id.txt"
        data = read_config(config / source)
        if data is not None:
            try:
                value = data.decode("utf-8-sig")
            except UnicodeError:
                raise ValueError(f"Invalid text in {source}.") from None
        else:
            source = "GoogleService-Info.plist"
            data = read_config(config / source)
            if data is None:
                return ""
            try:
                info = plistlib.loads(data)
            except Exception:
                # Parser errors can include arbitrary plist values, even from unrelated keys.
                raise ValueError(f"Cannot parse {source}.") from None
            if not isinstance(info, dict) or "CLIENT_ID" not in info:
                raise ValueError(f"Missing CLIENT_ID in {source}.")
            if "BUNDLE_ID" in info and info["BUNDLE_ID"] != bundle:
                raise ValueError(f"BUNDLE_ID in {source} must match {bundle}.")
            value = info["CLIENT_ID"]

    value = value.strip() if isinstance(value, str) else ""
    if not re.fullmatch(r"[0-9]+-[a-z0-9]+(?:-[a-z0-9]+)*\.apps\.googleusercontent\.com", value):
        raise ValueError(f"Expected a public Google iOS client ID in {source}.")
    return value


if __name__ == "__main__":
    try:
        print(client_id(Path(os.environ["HOME"]) / ".config" / "rytivo", os.environ, sys.argv[1]))
    except ValueError as error:
        sys.exit(str(error))
