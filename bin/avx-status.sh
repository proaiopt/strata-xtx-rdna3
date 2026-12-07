#!/usr/bin/env bash
# avalon-xtx: kort overzicht - versie, service, laatste update, live snelheid.
. "$(dirname "$(readlink -f "$0")")/avx-lib.sh"
[ -d "$AVALON_DIR/.git" ] && echo "avalon        : $(git_a log -1 --format='%h %cs %s') (ref $UPSTREAM_REF)"
echo "model         : $MODEL_REPO / $MAIN_GGUF, context $CONTEXT"
echo "rocm          : $ROCM_DIR ($(cat "$ROCM_DIR/.info/version" 2>/dev/null || echo ?))"
echo "service       : $(systemctl is-active "$SERVICE") ($(systemctl is-enabled "$SERVICE" 2>/dev/null)); timer: $(systemctl is-enabled "$AVX_NAME-update.timer" 2>/dev/null)"
echo "laatste update: $(cat "$STATE_DIR/last-update.json" 2>/dev/null || echo -)"
echo "health        : $(curl -fsS -m 5 "http://127.0.0.1:$PORT/health" 2>/dev/null || echo 'geen antwoord')"
