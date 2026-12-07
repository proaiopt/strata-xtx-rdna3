#!/usr/bin/env bash
# avalon-xtx: eerste installatie in de LXC. Idempotent: opnieuw draaien maakt af wat nog ontbreekt.
#
#   1. toolchain (avx-tools)           5. model + MTP-head downloaden (~41 GB), SHA-256 controleren
#   2. gebruiker + mappen              6. systemd-service, starten, rooktest
#   3. ROCm 10.2 (tarball)
#   4. Avalon clonen en llama-server bouwen voor gfx1100 (10-30 min)
#
# Opties: --no-start (alles behalve starten), --skip-check
. "$(dirname "$(readlink -f "$0")")/avx-lib.sh"
need_root
NO_START=0; SKIP_CHECK=0
for a in "$@"; do case "$a" in --no-start) NO_START=1 ;; --skip-check) SKIP_CHECK=1 ;; *) die "onbekende optie $a" ;; esac; done

install -d -m 0755 "/etc/$AVX_NAME" "$LOG_DIR" "$STATE_DIR"
exec > >(tee -a "$LOG_DIR/bootstrap-$(date +%Y%m%d-%H%M%S).log") 2>&1
[ -f "$AVX_CONF" ] || { cp "$AVX_SELF_DIR/avx.conf.example" "$AVX_CONF"; warn "nieuw: $AVX_CONF (standaardwaarden; pas aan en draai opnieuw als je wilt)"; }

if [ "$AVX_SELF_DIR" != "$AVX_DIR" ]; then   # overlay op zijn vaste plek
  say "overlay -> $AVX_DIR"
  install -d "$AVX_DIR"
  rsync -a --delete --exclude .git/ "$AVX_SELF_DIR"/ "$AVX_DIR"/ 2>/dev/null || cp -a "$AVX_SELF_DIR"/. "$AVX_DIR"/
fi
chmod +x "$AVX_DIR"/bin/* "$AVX_DIR"/host/*.sh 2>/dev/null
[ -d "$AVX_DIR/.git" ] && git -C "$AVX_DIR" config core.fileMode false

say "1/6 toolchain"
"$AVX_DIR/bin/avx-tools.sh" || die "avx-tools mislukte"

say "2/6 gebruiker $SERVICE_USER"
getent group render >/dev/null || groupadd -r render
getent group video  >/dev/null || groupadd -r video
id "$SERVICE_USER" >/dev/null 2>&1 || useradd -r -m -d "/home/$SERVICE_USER" -s /bin/bash "$SERVICE_USER"
usermod -aG render,video "$SERVICE_USER"
for d in /dev/kfd /dev/dri/renderD*; do   # de gid's van de doorgegeven devices
  [ -e "$d" ] || continue
  g=$(stat -c %g "$d"); gn=$(getent group "$g" | cut -d: -f1)
  [ -n "$gn" ] && usermod -aG "$gn" "$SERVICE_USER" || warn "$d heeft gid $g zonder groep in de container: zie host/proxmox-lxc.conf (gid=)"
done
mkdir -p "$(dirname "$AVALON_DIR")" "$DATA_DIR"
chown -R "$SERVICE_USER:$SERVICE_USER" "$DATA_DIR"
ok "$(id "$SERVICE_USER")"
[ -z "$API_KEY" ] && [ "$HOST" != "127.0.0.1" ] && warn "geen API-sleutel: iedereen op het netwerk kan de server gebruiken (API_KEY= in avx.conf)"
# geheugeninstellingen van Avalon (tegen GPU-haperingen bij geheugencompactie): in een LXC meestal niet schrijfbaar
printf '%s\n' "vm.compaction_proactiveness = 0" "vm.watermark_boost_factor = 0" "vm.watermark_scale_factor = 30" > /etc/sysctl.d/99-avalon-mem.conf
sysctl -q -p /etc/sysctl.d/99-avalon-mem.conf >/dev/null 2>&1 && ok "kernel-geheugeninstellingen gezet" \
  || warn "kernel-geheugeninstellingen (vm.*) niet te schrijven in de LXC: dat zijn hostinstellingen; Avalon werkt ook zonder"

[ $SKIP_CHECK -eq 1 ] || { say "controle"; "$AVX_DIR/bin/avx-check.sh" || die "los eerst de problemen hierboven op (of --skip-check)"; }

STOPPED=()
for c in $CONFLICTS; do   # RAM/GPU vrijmaken: een andere variant mag niet tegelijk draaien
  systemctl is-active -q "$c.service" 2>/dev/null && { systemctl stop "$c.service"; STOPPED+=("$c.service"); warn "$c.service gestopt (dezelfde GPU)"; }
done
trap 'rc=$?; if [ $rc -ne 0 ] && [ ${#STOPPED[@]} -gt 0 ]; then systemctl start "${STOPPED[@]}" && warn "${STOPPED[*]} weer gestart (installatie mislukt)"; fi' EXIT

say "3/6 ROCm 10.2"
rocm_install || die "ROCm uitpakken mislukte ($ROCM_URL)"
ok "ROCm: $ROCM_DIR ($(cat "$ROCM_DIR/.info/version" 2>/dev/null || echo versie onbekend))"
if [ -z "${AMDGPU_TARGETS:-}" ]; then die "AMDGPU_TARGETS leeg in $AVX_CONF"; fi
"$ROCM_DIR/bin/rocminfo" 2>/dev/null | grep -qw "$AMDGPU_TARGETS" && ok "rocminfo ziet $AMDGPU_TARGETS" || warn "rocminfo ziet $AMDGPU_TARGETS niet (GPU niet doorgegeven? zie avx-check)"

say "4/6 Avalon ($UPSTREAM_REF) clonen en bouwen voor $AMDGPU_TARGETS (10-30 min)"
if [ -d "$AVALON_DIR" ] && [ ! -d "$AVALON_DIR/.git" ] && [ -n "$(ls -A "$AVALON_DIR" 2>/dev/null)" ]; then
  mv "$AVALON_DIR" "$AVALON_DIR.pre-avx-$(date +%Y%m%d-%H%M)"; warn "bestaande map zonder git opzij gezet"
fi
if [ ! -d "$AVALON_DIR/.git" ]; then
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$AVALON_DIR"
  as_user git clone -q "$UPSTREAM_URL" "$AVALON_DIR" || die "clone mislukte"
fi
git_a remote set-url origin "$UPSTREAM_URL"
git_a fetch -q --tags origin || die "fetch mislukte"
target=$(git_a rev-parse -q --verify "origin/$UPSTREAM_REF^{commit}" 2>/dev/null || git_a rev-parse -q --verify "$UPSTREAM_REF^{commit}") || die "onbekende ref $UPSTREAM_REF in $UPSTREAM_URL"
git_a checkout -q -f --detach "$target" || die "checkout mislukte"
ok "Avalon: $(git_a log -1 --format='%h %cs %s')"
if [ -x "$SERVER_BIN" ] && [ "$(cat "$STATE_DIR/built-commit" 2>/dev/null)" = "$target" ]; then ok "llama-server is al gebouwd voor deze commit"
else
  build_server || die "bouwen mislukte (logs: $AVALON_DIR/build-configure.log en build.log)"
  echo "$target" > "$STATE_DIR/built-commit"; ok "gebouwd: $SERVER_BIN"
fi

say "5/6 model ($MODEL_REPO, ~$MODEL_GIB GiB; hervatbaar)"
if model_present && [ -s "$MODEL_DIR/.avx-verified" ]; then ok "model staat er al ($MODEL_DIR)"
else model_download || die "model downloaden/controleren mislukte (opnieuw draaien gaat verder waar het stopte)"; fi
chown -R "$SERVICE_USER:$SERVICE_USER" "$DATA_DIR"

say "6/6 service"
unit=/etc/systemd/system/$SERVICE
sed -e "s#^User=.*#User=$SERVICE_USER#; s#^Group=.*#Group=$SERVICE_USER#; s#^WorkingDirectory=.*#WorkingDirectory=$MODEL_DIR#" \
    -e "s#/opt/ai/avalon-xtx-rdna3/bin/#$AVX_DIR/bin/#; s#^Environment=AVX_CONF=.*#Environment=AVX_CONF=$AVX_CONF#" \
    -e "s#^Description=.*#Description=Avalon + Qwen4-35B-A3B op RX 7900 XTX ($AVX_NAME)#" \
    "$AVX_DIR/systemd/avalon-xtx.service" > "$unit"
for c in $CONFLICTS; do sed -i "/^\[Unit\]/a Conflicts=$c.service" "$unit"; done
sed -e "s#/opt/ai/avalon-xtx-rdna3/bin/#$AVX_DIR/bin/#" "$AVX_DIR/systemd/avalon-xtx-update.service" > "/etc/systemd/system/$AVX_NAME-update.service"
cp "$AVX_DIR/systemd/avalon-xtx-update.timer" "/etc/systemd/system/$AVX_NAME-update.timer"
chmod 0644 "$unit" "/etc/systemd/system/$AVX_NAME-update."*
systemctl daemon-reload
for c in $CONFLICTS; do   # een andere variant op dezelfde GPU: niet meer automatisch starten (blijft geïnstalleerd)
  if systemctl is-enabled -q "$c.service" 2>/dev/null || systemctl is-active -q "$c.service" 2>/dev/null; then
    systemctl disable -q --now "$c.service"; warn "$c.service gestopt en uit autostart (terug: systemctl disable --now $SERVICE && systemctl enable --now $c.service)"
  fi
done
systemctl enable -q "$SERVICE"
git_a tag -f "avx-good-$(date +%Y%m%d-%H%M)" "$target" >/dev/null 2>&1 || true
echo "$target" > "$STATE_DIR/good"
cmds=()
for f in "$AVX_DIR"/bin/avx-*.sh; do
  n=$(basename "$f" .sh); case "$n" in avx-lib|avx-serve) continue ;; esac
  ln -sf "$f" "/usr/local/bin/$CMD_PREFIX-${n#avx-}"; cmds+=("$CMD_PREFIX-${n#avx-}")
done
ok "commando's in /usr/local/bin: ${cmds[*]}"
if [ $NO_START -eq 1 ]; then ok "klaar (niet gestart): systemctl start $SERVICE"; exit 0; fi

systemctl restart "$SERVICE"
say "model laden (volg mee: journalctl -fu $SERVICE)"
wait_loaded "$UPDATE_SMOKE_TIMEOUT" || die "het model laadde niet binnen ${UPDATE_SMOKE_TIMEOUT}s: journalctl -u $SERVICE -n 200 (past de nieuwste main niet bij Qwen4? zet UPSTREAM_REF=qwen4-fixes-2026-12-05 in $AVX_CONF en draai avx-bootstrap opnieuw)"
smoke_test && ok "rooktest: antwoord bevat 'Paris'" || die "rooktest mislukte"
STOPPED=()   # gelukt: de andere variant blijft uit
ip=$(hostname -I 2>/dev/null | awk '{print $1}')
echo
ok "Avalon draait: http://${ip:-<lxc-ip>}:$PORT  (OpenAI: /v1)"
ok "status: $CMD_PREFIX-status"
