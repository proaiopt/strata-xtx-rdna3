#!/usr/bin/env bash
# avalon-xtx: Avalon bijwerken (nieuwe commit van UPSTREAM_REF), opnieuw bouwen, testen, bij falen automatische rollback.
#
#   1. toolchain bijwerken (avx-tools)      5. bouwen
#   2. overlay bijwerken (git pull)         6. starten + rooktest
#   3. upstream fetch                       7. gelukt: tag avx-good-*   mislukt: rollback naar de vorige binary
#   4. backup van build/bin, service stop
#
# Opties: --auto (vanuit de timer), --force (ook zonder nieuwe commit), --ref <tag|branch|commit> (eenmalig een andere
#         ref bouwen; vast zetten kan met UPSTREAM_REF in avx.conf), --no-tools, --rollback, --dry-run
# Exit: 0 ok/niets te doen, 4 build/test mislukt (teruggedraaid), 5 rollback mislukt
. "$(dirname "$(readlink -f "$0")")/avx-lib.sh"
need_root

AUTO=0; FORCE=0; REF=""; TOOLS=1; ROLLBACK=0; DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --auto) AUTO=1 ;; --force) FORCE=1 ;; --no-tools) TOOLS=0 ;; --rollback) ROLLBACK=1 ;; --dry-run) DRY=1 ;;
    --ref) REF="$2"; shift ;;
    *) die "onbekende optie $1 (zie de kop van dit script)" ;;
  esac; shift
done

install -d "$LOG_DIR" "$STATE_DIR"
exec 9>"/run/$AVX_NAME-update.lock"
flock -n 9 || die "er draait al een update"
LOG="$LOG_DIR/update-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG" 9>&-) 2>&1
STATUS="$STATE_DIR/last-update.json"
status() { local d=${2//\\/ }; d=${d//\"/\'}; d=${d//$'\n'/ }; d=${d//$'\r'/ }; d=${d//$'\t'/ }
  printf '{"time":"%s","result":"%s","detail":"%s","log":"%s"}\n' "$(date -Is)" "$1" "$d" "$LOG" > "$STATUS"; }
[ -d "$AVALON_DIR/.git" ] || die "$AVALON_DIR is geen clone: eerst avx-bootstrap.sh"

BACKUP="$STATE_DIR/prev"
was_active=0; systemctl is-active --quiet "$SERVICE" && was_active=1

start_and_test() {
  systemctl restart "$SERVICE" || return 1
  say "laden + rooktest (max ${UPDATE_SMOKE_TIMEOUT}s)"
  wait_loaded "$UPDATE_SMOKE_TIMEOUT" || { warn "model laadde niet"; journalctl -u "$SERVICE" -n 60 --no-pager; return 1; }
  smoke_test || return 1
  ok "rooktest geslaagd"
}

do_rollback() {   # terug naar $BACKUP (commit + binaries)
  say "ROLLBACK naar $(cat "$BACKUP/commit" 2>/dev/null)"
  [ -f "$BACKUP/commit" ] && [ -d "$BACKUP/bin" ] || { warn "geen backup in $BACKUP"; return 1; }
  systemctl stop "$SERVICE" 2>/dev/null
  git_a checkout -q -f --detach "$(cat "$BACKUP/commit")" || return 1
  rsync -a --delete "$BACKUP/bin"/ "$AVALON_DIR/build/bin"/ || return 1
  chown -R "$SERVICE_USER:$SERVICE_USER" "$AVALON_DIR/build/bin"
  cat "$BACKUP/commit" > "$STATE_DIR/built-commit"
  [ $was_active -eq 1 ] || [ $ROLLBACK -eq 1 ] || return 0
  start_and_test
}

if [ $ROLLBACK -eq 1 ]; then
  was_active=1
  do_rollback && { status rolled-back "handmatig"; ok "teruggezet"; exit 0; } || { status rollback-failed "handmatig"; exit 5; }
fi

if [ $TOOLS -eq 1 ] && [ "$UPGRADE_OS_PACKAGES" = yes ] && [ $DRY -eq 0 ]; then
  say "toolchain"; "$AVX_DIR/bin/avx-tools.sh" || warn "avx-tools gaf een fout (update gaat door)"
fi

if [ -d "$AVX_DIR/.git" ] && [ $DRY -eq 0 ]; then
  say "overlay bijwerken"
  git -C "$AVX_DIR" config core.fileMode false
  before=$(git -C "$AVX_DIR" rev-parse HEAD)
  git -C "$AVX_DIR" pull -q --ff-only && ok "overlay: $(git -C "$AVX_DIR" log -1 --format='%h %s')" \
    || warn "overlay: git pull --ff-only lukte niet (lokale wijzigingen?) - ga verder met wat er staat"
  chmod +x "$AVX_DIR"/bin/* 2>/dev/null
  if [ "$before" != "$(git -C "$AVX_DIR" rev-parse HEAD)" ] && [ -z "${AVX_REEXEC:-}" ]; then
    say "overlay veranderd: verder met de nieuwe versie van dit script"
    args=(--no-tools); [ $AUTO -eq 1 ] && args+=(--auto); [ $FORCE -eq 1 ] && args+=(--force); [ -n "$REF" ] && args+=(--ref "$REF")
    AVX_REEXEC=1 exec bash "$AVX_DIR/bin/avx-update.sh" "${args[@]}"
  fi
fi

say "upstream ophalen"
git_a fetch -q --tags --force origin || die "fetch mislukte"
want=${REF:-$UPSTREAM_REF}
target=$(git_a rev-parse -q --verify "origin/$want^{commit}" 2>/dev/null || git_a rev-parse -q --verify "$want^{commit}") || die "onbekende ref $want"
last=$(cat "$STATE_DIR/good" 2>/dev/null || true)
ok "upstream ($want): $(git_a log -1 --format='%h %cs %s' "$target")"
if [ $FORCE -eq 0 ] && [ "$last" = "$target" ]; then ok "niets nieuw"; status up-to-date ""; exit 0; fi
cur=$(git_a rev-parse HEAD 2>/dev/null || true)
[ -n "$cur" ] && git_a --no-pager log --format='   %h %s' "$cur..$target" 2>/dev/null | head -40
[ $DRY -eq 1 ] && exit 0

say "backup"
rm -rf "$BACKUP"; install -d "$BACKUP"
git_a rev-parse HEAD > "$BACKUP/commit"
[ -d "$AVALON_DIR/build/bin" ] && rsync -a "$AVALON_DIR/build/bin"/ "$BACKUP/bin"/
ok "vorige stand: $(cut -c1-9 "$BACKUP/commit") (+ build/bin)"

say "bouwen (service gestopt: de binary wordt vervangen)"
systemctl stop "$SERVICE" 2>/dev/null
git_a checkout -q -f --detach "$target" || die "checkout mislukte"
if ! build_server; then
  warn "bouwen mislukte"
  do_rollback && { status rolled-back "bouwen mislukte op $target"; exit 4; }
  status rollback-failed "bouwen mislukte op $target"; exit 5
fi
echo "$target" > "$STATE_DIR/built-commit"

if [ $was_active -eq 1 ] || [ $AUTO -eq 1 ]; then
  if ! start_and_test; then
    do_rollback && { status rolled-back "rooktest mislukte op $target"; exit 4; }
    status rollback-failed "rooktest mislukte op $target"; exit 5
  fi
fi

tag="avx-good-$(date +%Y%m%d-%H%M)"
git_a tag -f "$tag" "$target" >/dev/null
git_a tag -l 'avx-good-*' --sort=-creatordate | tail -n +$((KEEP_GOOD_TAGS + 1)) | while read -r t; do git_a tag -d "$t" >/dev/null; done
echo "$target" > "$STATE_DIR/good"
status ok "$(git_a log -1 --format='%h' "$target") ($want)"
ok "bijgewerkt: $tag"
