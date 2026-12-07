#!/usr/bin/env python3
"""avalon-xtx: controleer bestanden tegen de SHA-256 op Hugging Face.
  avx-verify.py REPO MAP            alle LFS-bestanden van de repo (zonder .jpg)
  avx-verify.py REPO MAP BESTAND    alleen dat bestand
Een fout of onvolledig bestand wordt verwijderd (opnieuw draaien downloadt het opnieuw)."""
import hashlib, json, os, sys, urllib.request
from concurrent.futures import ThreadPoolExecutor

repo, root = sys.argv[1], sys.argv[2]
only = sys.argv[3] if len(sys.argv) > 3 else None
tree = json.load(urllib.request.urlopen(f"https://huggingface.co/api/models/{repo}/tree/main?recursive=true"))
files = [(f["path"], f["lfs"]["oid"], f["size"]) for f in tree
         if f["type"] == "file" and f.get("lfs") and not f["path"].endswith(".jpg") and (only is None or f["path"] == only)]
if only and not files:
    sys.exit(f"{only} staat niet in {repo}")
done_path = os.path.join(root, ".avx-verified")
done = set(open(done_path).read().split()) if os.path.exists(done_path) else set()

def check(item):
    path, oid, size = item
    p = os.path.join(root, path)
    if not os.path.exists(p) or os.path.getsize(p) != size:
        return path, "ontbreekt of onvolledig"
    key = f"{path}:{oid}:{int(os.path.getmtime(p))}"
    if key in done:
        return path, key
    h = hashlib.sha256()
    with open(p, "rb") as f:
        while b := f.read(16 << 20):
            h.update(b)
    return path, key if h.hexdigest() == oid else "SHA-256 klopt niet"

bad = []
with ThreadPoolExecutor(max(1, min(8, os.cpu_count() or 1))) as ex:
    for path, r in ex.map(check, files):
        if ":" in r:
            done.add(r)
        else:
            bad.append(path); print(f"  {path}: {r}")
open(done_path, "w").write("\n".join(sorted(done)) + "\n")
if bad:
    for path in bad:
        try: os.remove(os.path.join(root, path))
        except FileNotFoundError: pass
    sys.exit(f"{len(bad)} bestand(en) verwijderd: draai de installatie opnieuw om ze te downloaden")
print(f"  {len(files)} bestand(en) OK ({repo})")
