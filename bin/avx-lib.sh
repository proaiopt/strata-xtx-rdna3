#!/usr/bin/env bash
# avalon-xtx: gedeelde functies. Wordt ge-"source"d door de andere avx-* scripts.
set -o pipefail

AVX_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AVX_NAME=avalon-xtx; CMD_PREFIX=avx; AVALON_DIR_DEFAULT=/opt/ai/avalon; CONFLICTS=
UPSTREAM_URL_DEFAULT=https://github.com/freriadoc/Avalon.git; UPSTREAM_REF_DEFAULT=main
# shellcheck disable=SC1091
[ -f "$AVX_SELF_DIR/variant.env" ] && . "$AVX_SELF_DIR/variant.env"
AVX_CONF="${AVX_CONF:-/etc/$AVX_NAME/avx.conf}"

# --- standaardwaarden (overschreven door avx.conf) ---
AVALON_DIR=$AVALON_DIR_DEFAULT
DATA_DIR=/opt/ai/Avalon-data
AVX_DIR="$AVX_SELF_DIR"
SERVICE_USER=avalon
ROCM_DIR=/opt/rocm-10.2
ROCM_URL=https://stable.repo.amd.com/rocm/core/tarball/therock-dist-linux-gfx110X-all-10.2.0.tar.gz
AMDGPU_TARGETS=gfx1100
UPSTREAM_URL=$UPSTREAM_URL_DEFAULT
UPSTREAM_REF=$UPSTREAM_REF_DEFAULT
KEEP_GOOD_TAGS=10
MODEL_REPO=freriadoc/Qwen4-35B-A3B-Avalon-GGUF
MAIN_GGUF=Qwen4-35B-A3B-Avalon-IQ4K-00001-of-00003.gguf
MTP_REPO=ggml-org/Qwen4-35B-A3B-GGUF
MTP_GGUF=mtp-Qwen4-35B-A3B-Q8_0.gguf
VISION=yes
MMPROJ_REPO=unsloth/Qwen4-35B-A3B-GGUF
MMPROJ=mmproj-F16.gguf
MODEL_GIB=39
DISK_GIB=44
HOST=0.0.0.0
PORT=8080
API_KEY=
CONTEXT=524288
BATCH=32768
UBATCH=32768
KV_K=q8_0
KV_V=q4_0
SPEC_DRAFT_N_MAX=2
UBATCH_DRAFT=1024
MOE_CACHE_MIN_EXPERT_KB=256
EXTRA_ARGS=""
BUILD_JOBS=
UPDATE_SMOKE_TIMEOUT=900
UPGRADE_OS_PACKAGES=yes
GIT_PPA=yes

# shellcheck disable=SC1090
[ -f "$AVX_CONF" ] && . "$AVX_CONF"
[ -z "$API_KEY" ] && [ -r "/etc/$AVX_NAME/api-key" ] && API_KEY="$(cat "/etc/$AVX_NAME/api-key")"

MODEL_DIR="$DATA_DIR/${MODEL_REPO#*/}"
SERVER_BIN="$AVALON_DIR/build/bin/llama-server"
VENV="$AVALON_DIR/.venv"
SERVICE=$AVX_NAME.service
LOG_DIR=/var/log/$AVX_NAME
STATE_DIR=/var/lib/$AVX_NAME

c_b=$'\e[1m'; c_g=$'\e[32m'; c_y=$'\e[33m'; c_r=$'\e[31m'; c_0=$'\e[0m'
[ -t 1 ] || { c_b=; c_g=; c_y=; c_r=; c_0=; }
say()  { printf '%s\n' "${c_b}==>${c_0} $*"; }
ok()   { printf '%s\n' "  ${c_g}ok${c_0}  $*"; }
warn() { printf '%s\n' "  ${c_y}!!${c_0}  $*" >&2; }
die()  { printf '%s\n' "  ${c_r}FOUT${c_0} $*" >&2; exit 1; }

need_root() {
  [ "$(id -u)" -eq 0 ] || die "draai dit als root (sudo $0 $*)"
  # deze scripts horen in de container: op de Proxmox-host zouden ze er een gebruiker, mappen en pakketten bij zetten
  if [ -d /etc/pve ] && command -v pveversion >/dev/null 2>&1; then
    die "dit is de Proxmox-host: draai dit in de container (host/install-ct.sh doet de hele installatie vanaf de host)"
  fi
}

as_user() {   # een commando als SERVICE_USER
  if [ "$(id -un)" = "$SERVICE_USER" ]; then "$@"; else runuser -u "$SERVICE_USER" -- "$@"; fi
}

git_a() { as_user git -C "$AVALON_DIR" "$@"; }   # git altijd als SERVICE_USER: geen root-bestanden in de clone

auth_header() { [ -n "$API_KEY" ] && printf 'Authorization: Bearer %s' "$API_KEY" || printf 'X-None: 1'; }

wait_loaded() {   # wacht tot /health 200 geeft (llama-server geeft 503 zolang het model laadt), max $1 s
  local t=${1:-600} i=0
  while [ $i -lt "$t" ]; do
    curl -fsS -m 5 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && return 0
    if ! systemctl is-active --quiet "$SERVICE"; then
      systemctl is-failed --quiet "$SERVICE" && return 2
    fi
    sleep 5; i=$((i + 5))
  done
  return 1
}

smoke_test() {    # één korte greedy vraag; 0 als het antwoord "Paris" bevat
  local out
  out=$(curl -fsS -m 300 "http://127.0.0.1:$PORT/v1/chat/completions" -H "$(auth_header)" \
        -H 'Content-Type: application/json' \
        -d '{"messages":[{"role":"user","content":"What is the capital of France? Answer with one word."}],
             "max_tokens":256,"temperature":0,"chat_template_kwargs":{"enable_thinking":false}}' 2>&1) || { warn "smoke: $out"; return 1; }
  printf '%s' "$out" | grep -qi 'paris' && return 0
  warn "smoke: onverwacht antwoord: $(printf '%s' "$out" | head -c 400)"
  return 1
}

rocm_ok() { [ -x "$ROCM_DIR/bin/amdclang++" ] && [ -x "$ROCM_DIR/bin/rocminfo" ]; }

rocm_install() {   # AMD's ROCm-tarball uitpakken in $ROCM_DIR (idempotent)
  rocm_ok && return 0
  local tmp="$ROCM_DIR.part"
  rm -rf "$tmp"; install -d "$tmp"
  say "ROCm downloaden en uitpakken in $ROCM_DIR (groot, eenmalig)"
  curl -fL --retry 5 --retry-delay 5 "$ROCM_URL" | tar -xz -C "$tmp" || { rm -rf "$tmp"; return 1; }
  rm -rf "$ROCM_DIR"; mv "$tmp" "$ROCM_DIR"
  rocm_ok
}

build_jobs() { echo "${BUILD_JOBS:-$(nproc)}"; }

build_server() {   # llama-server bouwen voor $AMDGPU_TARGETS (zoals de README van Avalon)
  local R=$ROCM_DIR
  as_user env PATH="$R/bin:/usr/local/bin:/usr/bin:/bin" ROCM_PATH="$R" \
    cmake -S "$AVALON_DIR" -B "$AVALON_DIR/build" -DGGML_HIP=ON -DAMDGPU_TARGETS="$AMDGPU_TARGETS" \
      -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER="$R/bin/amdclang" -DCMAKE_CXX_COMPILER="$R/bin/amdclang++" \
      -DCMAKE_PREFIX_PATH="$R" -DCMAKE_HIP_COMPILER="$R/lib/llvm/bin/clang++" -DCMAKE_HIP_FLAGS="-isystem $R/include" \
      > "$AVALON_DIR/build-configure.log" 2>&1 || { tail -20 "$AVALON_DIR/build-configure.log"; return 1; }
  as_user env PATH="$R/bin:/usr/local/bin:/usr/bin:/bin" ROCM_PATH="$R" \
    cmake --build "$AVALON_DIR/build" -j"$(build_jobs)" --target llama-server \
      > "$AVALON_DIR/build.log" 2>&1 || { tail -30 "$AVALON_DIR/build.log"; return 1; }
  [ -x "$SERVER_BIN" ]
}

model_present() { [ -f "$MODEL_DIR/$MAIN_GGUF" ] && [ -f "$MODEL_DIR/$MTP_GGUF" ] && { [ "$VISION" != yes ] || [ -f "$MODEL_DIR/$MMPROJ" ]; }; }

model_download() {   # model + MTP-head, hervatbaar, met SHA-256-controle tegen Hugging Face
  install -d -o "$SERVICE_USER" -g "$SERVICE_USER" "$DATA_DIR" "$MODEL_DIR"
  [ -x "$VENV/bin/python" ] || as_user python3 -m venv "$VENV" || return 1
  as_user "$VENV/bin/pip" install -q --upgrade --disable-pip-version-check "huggingface_hub>=0.34" || return 1
  as_user "$VENV/bin/hf" download "$MODEL_REPO" --local-dir "$MODEL_DIR" --exclude '*.jpg' --exclude '*.md' || return 1
  as_user "$VENV/bin/hf" download "$MTP_REPO" "$MTP_GGUF" --local-dir "$MODEL_DIR" || return 1
  if [ "$VISION" = yes ]; then
    as_user "$VENV/bin/hf" download "$MMPROJ_REPO" "$MMPROJ" --local-dir "$MODEL_DIR" || return 1
  fi
  say "SHA-256 van elk bestand controleren"
  as_user "$VENV/bin/python" "$AVX_DIR/bin/avx-verify.py" "$MODEL_REPO" "$MODEL_DIR" || return 1
  as_user "$VENV/bin/python" "$AVX_DIR/bin/avx-verify.py" "$MTP_REPO" "$MODEL_DIR" "$MTP_GGUF" || return 1
  if [ "$VISION" = yes ]; then
    as_user "$VENV/bin/python" "$AVX_DIR/bin/avx-verify.py" "$MMPROJ_REPO" "$MODEL_DIR" "$MMPROJ" || return 1
  fi
}
