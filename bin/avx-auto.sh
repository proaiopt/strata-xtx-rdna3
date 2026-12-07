#!/usr/bin/env bash
# avalon-xtx: de installatie zonder tussenkomst (draait in de container; install.sh start dit).
# Mislukt de installatie, dan is opnieuw draaien veilig: de bootstrap gaat verder waar hij stopte.
here=$(dirname "$(readlink -f "$0")")
. "$here/avx-lib.sh"
need_root
chmod +x "$here"/*.sh "$here"/../host/*.sh 2>/dev/null   # via de GitHub-website geupload: geen uitvoerbit

say "AUTO: installatie"
bash "$here/avx-bootstrap.sh" || die "installatie mislukte (zie hierboven; opnieuw starten gaat verder waar het stopte)"

ok "AUTO KLAAR."
