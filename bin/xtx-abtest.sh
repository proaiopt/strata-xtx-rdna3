#!/usr/bin/env bash
# strata-xtx: A/B-test van het basisprofiel (PROFILE uit xtx.conf, standaard rdna3) tegen datzelfde profiel zonder
# een of meer schakelaars (gepaard per run).
#   bash /opt/ai/strata-xtx-rdna3/bin/xtx-abtest.sh STRATA_GR_FUSED STRATA_WAIT_FUSE   zonder deze schakelaar(s)
# 8k-prompt, 10 runs, 6 rondes. Draait als losse service 'xtx-abtest' (venster sluiten stopt hem niet).
# Log: /var/log/xtx-abtest.log. Klaar = regel 'ABTEST KLAAR'. Het tijdelijke profiel wordt na afloop verwijderd.
here=$(dirname "$(readlink -f "$0")")
LOG=/var/log/xtx-abtest.log
if [ "${1:-}" != "--run" ]; then
  [ "$(id -u)" -eq 0 ] || { echo "FOUT: draai als root" >&2; exit 1; }
  systemctl stop xtx-abtest 2>/dev/null; systemctl reset-failed xtx-abtest 2>/dev/null
  echo "=== start $(date -Is)" >> "$LOG"
  systemd-run --unit=xtx-abtest --collect -p StandardOutput=append:"$LOG" -p StandardError=append:"$LOG" \
    /bin/bash "$here/xtx-abtest.sh" --run "$@" </dev/null || { echo "FOUT: starten mislukte" >&2; exit 1; }
  echo "A/B-test gestart. Log volgen (Ctrl+C stopt alleen het meekijken)."
  exec tail -n +1 -f "$LOG"
fi
shift
FLAGS="$*"
. "$here/xtx-lib.sh"
need_root
[ -n "$FLAGS" ] || die "geef een of meer schakelaars, bv. xtx-abtest.sh STRATA_GR_FUSED"
P="$XTX_DIR/profiles"
A=$PROFILE
B=zonder-test
[ -f "$P/$A.json" ] || die "geen $P/$A.json"
trap 'rm -f "$P/$B.json"' EXIT
python3 - "$P/$A.json" "$P/$B.json" $FLAGS <<'EOF' || die "profiel $B maken mislukte"
import json, sys
src, dst, flags = sys.argv[1], sys.argv[2], sys.argv[3:]
d = json.load(open(src))
assert "inherits" not in d, "het basisprofiel moet plat zijn (geen inherits)"
for f in flags:
    if f not in d.get("env", {}): sys.exit(f"{f} staat niet in het basisprofiel")
    d["env"].pop(f)
d["description"] = "Tijdelijk (xtx-abtest): basisprofiel zonder " + ", ".join(flags) + "."
json.dump(d, open(dst, "w"), indent=1)
EOF
say "ABTEST: $A tegen $A zonder $FLAGS (8k, 10 runs, 6 rondes)"
bash "$here/xtx-bench.sh" --sizes 8k --runs 10 --rounds 6 "$A" "$B" || die "de meting mislukte"
d=$(ls -dt "$STATE_DIR"/bench/*/ 2>/dev/null | head -1)
say "gepaarde vergelijking (zelfde prompt, zelfde ronde, zelfde run)"
python3 - "${d}results.jsonl" "$A" "$B" "$FLAGS" <<'EOF' | tee "${d}abtest.txt"
import json, math, statistics, sys
path, base, b, flags = sys.argv[1:5]
rows = [json.loads(l) for l in open(path) if l.strip()]
A = [r for r in rows if r["label"] == base]
Bv = [r for r in rows if r["label"] == b]
pairs = [(x["decode_tps"], y["decode_tps"]) for x, y in zip(A, Bv)
         if x["run"] == y["run"] and not x.get("cache_n") and not y.get("cache_n") and x["decode_tps"] and y["decode_tps"]]
a = [p[0] for p in pairs]; z = [p[1] for p in pairs]; dif = [q - p for p, q in pairs]
n = len(dif); m = statistics.mean(dif); se = statistics.stdev(dif) / math.sqrt(n); ma = statistics.mean(a)
print(f"paren: {n}")
print(f"{base:<26}mediaan {statistics.median(a):.1f}  gemiddeld {ma:.1f} tok/s")
print(f"zonder {flags:<19}mediaan {statistics.median(z):.1f}  gemiddeld {statistics.mean(z):.1f} tok/s")
print(f"verschil (zonder - met): {m:+.2f} tok/s = {100*m/ma:+.1f}%, 95%-interval {100*(m-2*se)/ma:+.1f}% .. {100*(m+2*se)/ma:+.1f}%")
print(f"zonder sneller in {sum(1 for x in dif if x > 0)} van {n} paren")
if m - 2 * se > 0: print("conclusie: zonder deze schakelaar(s) is sneller (interval helemaal boven 0)")
elif m + 2 * se < 0: print("conclusie: deze schakelaar(s) helpen (interval helemaal onder 0)")
else: print("conclusie: geen aantoonbaar verschil (interval bevat 0)")
EOF
ok "ABTEST KLAAR. Resultaten: ${d:-?}"
