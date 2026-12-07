#!/usr/bin/env bash
# avalon-xtx: controleer of de LXC klaar is voor Avalon + Qwen4 op de RX 7900 XTX. Verandert niets.
. "$(dirname "$(readlink -f "$0")")/avx-lib.sh"
fails=0
bad() { warn "$*"; fails=$((fails + 1)); }

say "container"
ok "virtualisatie: $(systemd-detect-virt -c 2>/dev/null || echo onbekend); kernel $(uname -r) (= de Proxmox-host: amdgpu/KFD komen van daar)"
. /etc/os-release; ok "OS: $PRETTY_NAME, $(nproc) CPU's"
grep -q avx2 /proc/cpuinfo && ok "CPU: AVX2$(grep -q avx512f /proc/cpuinfo && echo ' + AVX-512')" || warn "CPU zonder AVX2: de experts op de CPU gebruiken trage generieke kernels"

say "GPU-toegang"
if [ -e /dev/kfd ]; then
  ls -l /dev/kfd | awk '{print "  ok  /dev/kfd " $1 " " $3 ":" $4}'
  [ -r /dev/kfd ] && [ -w /dev/kfd ] || [ "$(id -u)" -eq 0 ] || bad "/dev/kfd niet lees/schrijfbaar voor $(id -un)"
else bad "/dev/kfd ontbreekt: geef het door in de LXC-config (host/proxmox-lxc.conf)"; fi
rn=$(ls /dev/dri/renderD* 2>/dev/null | head -1)
[ -n "$rn" ] && ls -l /dev/dri/ | sed 's/^/      /' || bad "/dev/dri/renderD* ontbreekt"
if id "$SERVICE_USER" >/dev/null 2>&1; then
  for d in /dev/kfd $rn; do
    [ -e "$d" ] || continue
    if runuser -u "$SERVICE_USER" -- sh -c ': 1<>"$1"' _ "$d" 2>/dev/null; then ok "$SERVICE_USER kan $d openen"
    else bad "$SERVICE_USER kan $d niet openen: gid van het device ($(stat -c %g "$d")) moet render/video in de container zijn"; fi
  done
fi
nodes=/sys/class/kfd/kfd/topology/nodes
if [ -d $nodes ]; then
  for n in $nodes/*; do
    gid=$(awk '/gfx_target_version/{print $2}' "$n/properties" 2>/dev/null); [ "${gid:-0}" = 0 ] && continue
    ok "KFD node $(basename "$n"): gfx_target_version $gid ($([ "$gid" = 110000 ] && echo 'gfx1100 = RX 7900 XT/XTX/GRE' || echo 'andere kaart'))"
  done
else bad "$nodes ontbreekt (amdgpu niet geladen op de host?)"; fi
for card in /sys/class/drm/card*/device; do
  [ -f "$card/vendor" ] && [ "$(cat "$card/vendor")" = 0x1002 ] || continue
  vr=$(cat "$card/mem_info_vram_total" 2>/dev/null)
  ok "$(basename "$(readlink -f "$card")"): VRAM $((${vr:-0} >> 20)) MiB; PCIe $(cat "$card/current_link_speed" 2>/dev/null) x$(cat "$card/current_link_width" 2>/dev/null) (max $(cat "$card/max_link_speed" 2>/dev/null) x$(cat "$card/max_link_width" 2>/dev/null))"
  [ $(( ${vr:-0} >> 20 )) -ge 19000 ] || warn "minder dan 20 GB VRAM: 512k context met MTP past misschien niet"
done

say "geheugen"
mt=$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo); ma=$(awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo)
ok "MemTotal ${mt} GiB, MemAvailable ${ma} GiB (lxcfs-waarden)"
[ "$mt" -ge 14 ] || bad "$mt GiB RAM: te weinig voor Qwen4-35B-A3B (experts + embeddingtabel, ~36 GB, staan in RAM)"
[ "$mt" -ge 56 ] || warn "$mt GiB RAM: Qwen4 is alleen met 64 GB gemeten; daaronder wordt er van schijf herlezen"
ml1=$(awk '/Max locked memory/{print $4}' /proc/1/limits 2>/dev/null); ml2=$(awk '/Max locked memory/{print $5}' /proc/1/limits 2>/dev/null)
if [ "$ml1" = unlimited ] && [ "$ml2" = unlimited ]; then ok "memlock (container-init): unlimited"
else bad "memlock van de container = ${ml1:-?}/${ml2:-?} (soft/hard): zet op de Proxmox-host 'lxc.prlimit.memlock: unlimited' in /etc/pve/lxc/<CTID>.conf en herstart de container (host/set-memlock.sh)"; fi
sw=$(awk '/SwapTotal/{print int($2/1048576)}' /proc/meminfo); [ "$sw" -eq 0 ] && ok "geen swap" || warn "swap ${sw} GiB: zet swap: 0 voor de LXC"

say "opslag"
dd=$DATA_DIR; while [ ! -d "$dd" ] && [ "$dd" != / ]; do dd=$(dirname "$dd"); done   # de map bestaat misschien nog niet
ok "$DATA_DIR op: $(findmnt -no FSTYPE,SOURCE -T "$dd" 2>/dev/null)"
have=$(du -sk "$MODEL_DIR" 2>/dev/null | cut -f1); have=${have:-0}
avail=$(( ($(df -Pk "$dd" | awk 'NR==2{print $4}') + have) / 1048576 ))
[ "$avail" -ge "$DISK_GIB" ] && ok "vrij voor het model: $avail GiB (nodig ~$DISK_GIB)" || bad "$avail GiB vrij: het model heeft ~$DISK_GIB GiB nodig"

say "software"
if rocm_ok; then ok "ROCm: $ROCM_DIR ($(cat "$ROCM_DIR/.info/version" 2>/dev/null || echo versie onbekend))"; else ok "ROCm: nog niet uitgepakt in $ROCM_DIR (doet de bootstrap)"; fi
for t in git gcc cmake ninja python3 curl jq tar; do command -v $t >/dev/null && ok "$t $($t --version 2>&1 | head -1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)" || bad "$t ontbreekt (avx-tools.sh)"; done
if [ -d "$AVALON_DIR/.git" ]; then
  ok "Avalon: $(git_a log -1 --format='%h %cs %s')"
  [ -x "$SERVER_BIN" ] && ok "llama-server gebouwd: $SERVER_BIN"
fi
systemctl list-unit-files "$SERVICE" >/dev/null 2>&1 && ok "service: $(systemctl is-active "$SERVICE" 2>/dev/null) / $(systemctl is-enabled "$SERVICE" 2>/dev/null)"
echo
[ $fails -eq 0 ] && ok "geen blokkerende problemen" || { warn "$fails blokkerend(e) probleem/problemen"; exit 1; }
