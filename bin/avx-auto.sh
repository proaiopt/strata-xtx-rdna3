#!/usr/bin/env bash
# avalon-xtx: de installatie zonder tussenkomst (draait in de container; install.sh start dit).
# Mislukt de installatie, dan is opnieuw draaien veilig: de bootstrap gaat verder waar hij stopte.
here=$(dirname "$(readlink -f "$0")")
. "$here/avx-lib.sh"
need_root
chmod +x "$here"/*.sh "$here"/../host/*.sh 2>/dev/null   # via de GitHub-website geupload: geen uitvoerbit

say "AUTO: installatie"
bash "$here/avx-bootstrap.sh" || die "installatie mislukte (zie hierboven; opnieuw starten gaat verder waar het stopte)"

say "AUTO: korte meting (8K en 32K, ongeveer 1 minuut)"
if command -v python3 >/dev/null 2>&1; then
  install -d "$STATE_DIR"
  AVX_PORT=$PORT AVX_API_KEY=$API_KEY timeout 600 python3 "$here/avx-bench.py" --label installatie --out "$STATE_DIR/bench-installatie.jsonl" \
    --sizes 8k,32k --runs 2 --decode 256 || warn "meting mislukte of duurde te lang (de installatie zelf is klaar)"
else warn "python3 ontbreekt: meting overgeslagen"; fi

ok "AUTO KLAAR."
