#!/usr/bin/env bash
# strata-xtx: test per schakelaar of hij snelheid kost (leave-one-out) op het basisprofiel (PROFILE uit xtx.conf, rdna3).
# Maakt tijdelijk per schakelaar een profiel "zonder-<SCHAKELAAR>" (basisprofiel min die ene schakelaar), meet ze tegen
# het basisprofiel (8k-prompt, 10 runs, 3 rondes) en ruimt de tijdelijke profielen daarna op.
# Draait als losse service 'xtx-flagtest' (venster sluiten stopt hem niet). Log: /var/log/xtx-flagtest.log.
#   bash /opt/ai/strata-xtx-rdna3/bin/xtx-flagtest.sh                          standaard: de decode-schakelaars van de fork
#   bash /opt/ai/strata-xtx-rdna3/bin/xtx-flagtest.sh STRATA_GR_FUSED STRATA_QFUSE   alleen deze
# Duur: ~10-15 min per profiel per ronde (standaardlijst: 13 profielen x 3 rondes, enkele uren).
# Klaar = regel 'FLAGTEST KLAAR'. Is een "zonder-X" duidelijk sneller dan het basisprofiel, dan kost X snelheid.
here=$(dirname "$(readlink -f "$0")")
LOG=/var/log/xtx-flagtest.log
DEFAULT_FLAGS="STRATA_QFUSE STRATA_GR_RDNA STRATA_GR_RDNA_Q8 STRATA_GR_RDNA_A8 STRATA_RDNA_Q6K STRATA_RDNA_MMVQ_WAVE STRATA_WAIT_FUSE STRATA_ROUTE_PUBLISH STRATA_COMBINE_CPU STRATA_GR_INJ_UP STRATA_GR_FUSED STRATA_ADAPT_OVERLAP"
if [ "${1:-}" != "--run" ]; then
  [ "$(id -u)" -eq 0 ] || { echo "FOUT: draai als root" >&2; exit 1; }
  systemctl stop xtx-flagtest 2>/dev/null; systemctl reset-failed xtx-flagtest 2>/dev/null
  echo "=== start $(date -Is)" >> "$LOG"
  systemd-run --unit=xtx-flagtest --collect -p StandardOutput=append:"$LOG" -p StandardError=append:"$LOG" \
    /bin/bash "$here/xtx-flagtest.sh" --run "$@" </dev/null || { echo "FOUT: starten mislukte" >&2; exit 1; }
  echo "schakelaartest gestart. Log volgen (Ctrl+C stopt alleen het meekijken)."
  exec tail -n +1 -f "$LOG"
fi
shift
FLAGS="${*:-$DEFAULT_FLAGS}"
. "$here/xtx-lib.sh"
need_root
P="$XTX_DIR/profiles"
BASE=$PROFILE
[ -f "$P/$BASE.json" ] || die "geen $P/$BASE.json"
arms=("$BASE")
cleanup() { for f in $FLAGS; do rm -f "$P/zonder-${f#STRATA_}.json"; done; }
trap cleanup EXIT
for f in $FLAGS; do
  n="zonder-${f#STRATA_}"
  python3 - "$P/$BASE.json" "$P/$n.json" "$f" <<'EOF' || die "profiel $n maken mislukte"
import json, sys
src, dst, flag = sys.argv[1:4]
d = json.load(open(src))
assert "inherits" not in d, "het basisprofiel moet plat zijn (geen inherits)"
if flag not in d.get("env", {}): sys.exit(f"{flag} staat niet in het basisprofiel")
d["env"].pop(flag)
d["description"] = f"Tijdelijk (xtx-flagtest): basisprofiel zonder {flag}."
json.dump(d, open(dst, "w"), indent=1)
EOF
  arms+=("$n")
done
say "FLAGTEST: ${arms[*]} (8k, 10 runs, 3 rondes)"
bash "$here/xtx-bench.sh" --sizes 8k --runs 10 --rounds 3 "${arms[@]}" || die "de meting mislukte"
d=$(ls -dt "$STATE_DIR"/bench/*/ 2>/dev/null | head -1)
say "decode per profiel (alle runs, alle rondes)"
python3 - "${d}results.jsonl" "$BASE" <<'EOF' | tee "${d}flagtest.txt"
import json, statistics, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
rows = [r for r in rows if not r.get("cache_n") and r.get("decode_tps")]
labels = list(dict.fromkeys(r["label"] for r in rows))
base = sys.argv[2]
ref = statistics.median(r["decode_tps"] for r in rows if r["label"] == base)
print(f"{'profiel':<22}{'n':>4}{'mediaan':>9}{'gemiddeld':>11}{'laagste':>9}{'t.o.v. basis':>17}")
for L in labels:
    v = [r["decode_tps"] for r in rows if r["label"] == L]
    m = statistics.median(v)
    rel = "" if L == base else f"{100 * (m / ref - 1):+.1f}%"
    print(f"{L:<22}{len(v):>4}{m:>9.1f}{statistics.mean(v):>11.1f}{min(v):>9.1f}{rel:>17}")
print("\n+% = zonder die schakelaar sneller (de schakelaar kost snelheid); -% = de schakelaar helpt.")
EOF
ok "FLAGTEST KLAAR. Resultaten: ${d:-?}"
