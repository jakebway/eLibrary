"""Puts the zlibrary plugin's current server lists into the app (eLibrary/Resources/servers.json), so every build starts
up to date. The app then keeps them current by itself. If the plugin can't be reached, the copy in the repo is used."""
import json, os, re, sys, time, urllib.request

BASE = "https://raw.githubusercontent.com/ZlibraryKO/zlibrary.koplugin/main/"
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "eLibrary", "Resources", "servers.json")
HOST = re.compile(r"^[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}$")


def get(path):
    with urllib.request.urlopen(BASE + path, timeout=20) as r:
        return r.read().decode("utf-8")


def clean(hosts):
    out = []
    for h in (x.strip().lower() for x in hosts):
        if HOST.match(h) and not h.endswith(".onion") and h not in out:
            out.append(h)
    return out


try:
    domains = clean(d.get("domain", "") for d in json.loads(get("assets/domains.json"))["domains"])
    table = re.search(r"SEED_URLS\s*=\s*\{(.*?)\n\}", get("zlibrary/config_catalog.lua"), re.S).group(1)
    lines = [l.strip() for l in table.splitlines()]
    seeds = clean(m.group(1) for l in lines if not l.startswith("--") for m in [re.search(r'"https?://([^/"]+)', l)] if m)
    if len(domains) < 5 or len(seeds) < 3:
        raise ValueError(f"lists look cut short ({len(seeds)} + {len(domains)})")
    with open(OUT, "w") as f:
        json.dump({"updated": int(time.time()), "seeds": seeds, "domains": domains}, f, indent=1)
    print(f"Server list: {len(seeds)} built-in + {len(domains)} from the plugin")
except Exception as e:
    print(f"::warning::Server list not refreshed, using the saved copy: {e}", file=sys.stderr)
