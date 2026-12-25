#!/usr/bin/env bash
# =====================================================================
# boot.sh — VPS baru, sekali jalan, langsung bisa chat lagi di Telegram
#
#   bash <(curl -fsSL https://raw.githubusercontent.com/nicostore/boot/main/boot.sh)
#
# Urutan otomatis: apt dasar -> rclone -> install Hermes -> unduh archive ->
#   restore hermes(+xrouter) -> restore root -> tool pendukung -> xrouter hidup
#   (node_modules + unit systemd + tunnel) -> jadwal backup -> cek kesehatan.
#
# Pilihan:
#   --fast            lewati apt upgrade + setup-tools (paling cepat)
#   --mode hermes|root|both    --source login|link    --link <url>
#   --code '<URL 127.0.0.1 yang kamu copy setelah approve>'   (kredensial Drive)
#   --fix-xrouter     hanya siapkan/hidupkan xrouter + tunnel (idempoten, aman diulang)
#   --dry             bareng --fix-xrouter: cuma melaporkan, tidak mengubah sistem
#   --selftest        uji parser, tidak mengubah sistem
# =====================================================================
set -euo pipefail
export TZ=Asia/Jakarta
export HOME="${HOME:-/root}"
export DEBIAN_FRONTEND=noninteractive
PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# Muat PATH instalasi Hermes/nvm secara otomatis di shell non-interaktif.
# Cron/systemd/ssh 'host cmd' TIDAK membaca .bashrc, jadi kalau node/k mentejung
# dari PATH, script gagal walau tool-nya terpasang. init_path() idempoten.
init_path() {
  [ -n "${HERMES_PATH_INIT:-}" ] && return 0
  export HERMES_PATH_INIT=1
  # node/npm/pnpm python dari ~/.hermes/tools (paling sering dipakai)
  local d
  for d in /root/.hermes/tools/*/bin /root/.hermes/tools/*; do
    [ -d "$d" ] && case ":$PATH:" in *":$d:"*) ;; *) PATH="$PATH:$d" ;; esac
  done
  if [ -s /root/.nvm/nvm.sh ]; then
    . /root/.nvm/nvm.sh >/dev/null 2>&1 || true
    local n
    n="$(command -v node 2>/dev/null || true)"
    [ -n "$n" ] && PATH="$(dirname "$n"):$PATH"
  fi
  case ":$PATH:" in *":/root/.local/bin:"*) ;; *) PATH="/root/.local/bin:$PATH" ;; esac
  export PATH
}
init_path

# OAuth app (dipakai device-flow login kalau rclone.conf belum ada di VPS baru).
RCLONE_CONF="${RCLONE_CONF:-/root/.config/rclone/rclone.conf}"
CLIENT_ID="${RCLONE_CLIENT_ID:-134267350051-5b5gm965bfra0dfmdh77c0i72kl2sc32.apps.googleusercontent.com}"
CLIENT_SECRET="${RCLONE_CLIENT_SECRET:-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}"
SCOPE="https://www.googleapis.com/auth/drive.file"
REMOTE="${BACKUP_REMOTE:-gdrive}"
RCLONE="${RCLONE:-rclone}"
HOURLY_DIR="${BACKUP_DIR:-hermes-backups}"
HERMES_HOME="${HERMES_HOME:-/root/.hermes}"

MODE=""; SOURCE=""; LINK=""; LINK2=""; ROOT_PASS=""; RESET_STATE=0; GD_CODE=""
DO_UPGRADE=1; DO_APT=1; DO_TOOLS=1; DO_CRON=1; FIX_XR=0; DRY=0; TMP_ARCH="/root"

say()  { printf '\n\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[X]\033[0m %s\n' "$*" >&2; exit 1; }

# ------------------------------------------------- xrouter: node_modules + unit + tunnel
node_bin() {
  local n
  n="$(ls -1 /root/.hermes/tools/node-*/bin/node 2>/dev/null | head -1 || true)"
  [ -n "$n" ] || n="$(command -v node 2>/dev/null || true)"
  printf '%s' "$n"
}

setup_xrouter() {
  say "xrouter: node_modules + service + tunnel"
  [ -d /opt/xrouter ] || { warn "/opt/xrouter tidak ada — archive hermes/root belum di-restore?"; return 0; }
  local node npm_bin
  node="$(node_bin)"
  if [ -z "$node" ] && [ -s /root/.nvm/nvm.sh ]; then
    # shell non-interaktif tidak membaca .bashrc -> nvm tidak otomatis aktif
    . /root/.nvm/nvm.sh >/dev/null 2>&1 || true
    node="$(command -v node 2>/dev/null || true)"
  fi
  if [ -z "$node" ] && [ -f /root/hermes-backup/setup-tools.sh ]; then
    say "node belum ada — pasang lewat setup-tools.sh dulu"
    bash /root/hermes-backup/setup-tools.sh >/dev/null 2>&1 || true
    node="$(node_bin)"
  fi
  if [ -z "$node" ]; then
    warn "node tetap tidak ada — jalankan manual: bash /root/hermes-backup/setup-tools.sh"
    return 1
  fi
  echo "   node: $node ($("$node" -v 2>/dev/null))"

  npm_bin="$(dirname "$node")/npm"; [ -x "$npm_bin" ] || npm_bin="$(command -v npm || true)"
  if [ -z "$npm_bin" ]; then warn "npm tidak ketemu di samping node"; return 1; fi

  # npm shebang-nya #!/usr/bin/env node -> node HARUS ada di PATH saat npm dipanggil.
  # Jangan andalkan init_path/source .bashrc: export di sini supaya langkah ini mandiri.
  export PATH="$(dirname "$node"):$PATH"

  # Paket siap-pakai (node_modules + .next) dari Drive -> tidak perlu npm install / npm run build
  DEPS_BUNDLE="/root/hermes-backup/out/xrouter-deps.tar.zst"
  command -v zstd >/dev/null || { if [ "$DRY" = "1" ]; then echo "   [dry] apt-get install zstd"; else apt-get install -y -qq zstd >/dev/null 2>&1 || true; fi; }
  if [ ! -s "$DEPS_BUNDLE" ] && [ -s "$RCLONE_CONF" ]; then
    if [ "$DRY" = "1" ]; then
      echo "   [dry] unduh XROUTER-DEPS.tar.zst dari Drive"
    else
      mkdir -p "$(dirname "$DEPS_BUNDLE")"
      "$RCLONE" --config "$RCLONE_CONF" copy "$REMOTE:$HOURLY_DIR/XROUTER-DEPS.tar.zst" "$(dirname "$DEPS_BUNDLE")" >/dev/null 2>&1 || true
    fi
  fi
  if [ -s "$DEPS_BUNDLE" ] && { [ ! -d /opt/xrouter/node_modules/next/dist/bin ] || [ ! -f /opt/xrouter/.next/BUILD_ID ]; }; then
    if [ "$DRY" = "1" ]; then
      echo "   [dry] ekstrak XROUTER-DEPS.tar.zst -> /opt/xrouter (tanpa npm install/build)"
    elif tar -I 'zstd -d' -xf "$DEPS_BUNDLE" -C /opt/xrouter 2>/dev/null; then
      echo "   deps: node_modules + .next dipulihkan dari paket siap-pakai"
    else
      warn "ekstrak paket deps gagal - jatuh ke npm install + build"
    fi
  fi

  if [ ! -d /opt/xrouter/node_modules/next/dist/bin ]; then
    if [ "$DRY" = "1" ]; then echo "   [dry] npm install (PENUH, jangan --omit=dev) di /opt/xrouter"
    elif ( cd /opt/xrouter && "$npm_bin" install --no-audit --no-fund --loglevel=error ); then
      echo "   node_modules: terpasang (install penuh)"
    else
      warn "npm install gagal — manual: cd /opt/xrouter && npm install"
    fi
  else
    echo "   node_modules: lengkap (next ada) — dilewati"
  fi

  # .next WAJIB ada: tanpa production build, `next start` gagal -> xrouter crash-loop -> 502 Bad Gateway
  if [ ! -f /opt/xrouter/.next/BUILD_ID ]; then
    if [ "$DRY" = "1" ]; then echo "   [dry] npm run build (next build) di /opt/xrouter"
    elif ( cd /opt/xrouter && "$npm_bin" run build ); then
      echo "   .next: terbangun"
    else
      warn ".next gagal dibangun — xrouter akan crash-loop. Manual: cd /opt/xrouter && npm run build"
    fi
  else
    echo "   .next: sudah ada"
  fi

  if [ -f /etc/systemd/system/xrouter.service ]; then
    if [ "$DRY" = "1" ]; then
      echo "   [dry] ExecStart xrouter.service -> $node custom-server.js"
    else
      sed -i -E "s|^ExecStart=.*node .*custom-server.js|ExecStart=$node custom-server.js|" /etc/systemd/system/xrouter.service
      systemctl daemon-reload
      systemctl enable xrouter.service >/dev/null 2>&1 || true
      systemctl restart xrouter.service >/dev/null 2>&1 || true
      code=000
      for i in $(seq 1 15); do
        code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://127.0.0.1:20128/api/health 2>/dev/null || echo 000)"
        [ "$code" = "200" ] && break
        sleep 2
      done
      if [ "$code" = "200" ]; then
        echo "   service xrouter: aktif (health HTTP 200)"
      else
        warn "xrouter belum melayani (HTTP $code) — journalctl -u xrouter -n 40"
        systemctl status xrouter --no-pager 2>/dev/null | head -6 | sed 's/^/      /'
      fi
    fi
  else
    warn "unit /etc/systemd/system/xrouter.service tidak ada (archive hermes belum di-restore?)"
  fi

  if [ -f /etc/systemd/system/cloudflared-xrouter.service ]; then
    # Archive lama bisa membawa unit dengan token tunnel lama (cf_tunnel_token,
    # tunnel yang tidak lagi punya route hostname -> domain 530 walau service
    # aktif, kejadian 11 Des 2026). Kalau file token tunnel yang benar ada,
    # arahkan unit ke sana sebelum start. Idempotent: unit yang sudah benar
    # tidak berubah.
    if [ "$DRY" != "1" ] && [ -f /root/.secrets/cf_tunnel_token_xrouter_new ] \
       && grep -q 'cf_tunnel_token$' /etc/systemd/system/cloudflared-xrouter.service; then
      sed -i 's|cf_tunnel_token$|cf_tunnel_token_xrouter_new|' /etc/systemd/system/cloudflared-xrouter.service
      systemctl daemon-reload
      echo "   tunnel xrouter : token unit diarahkan ke cf_tunnel_token_xrouter_new"
    fi
    if ! command -v cloudflared >/dev/null; then
      if [ "$DRY" = "1" ]; then
        echo "   [dry] akan install cloudflared ke /usr/local/bin"
      else
        curl -fsSL -o /usr/local/bin/cloudflared \
          https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 \
          && chmod +x /usr/local/bin/cloudflared && echo "   cloudflared: terpasang"
      fi
    fi
    if [ "$DRY" = "1" ]; then
      echo "   [dry] akan start cloudflared-xrouter"
    elif systemctl enable --now cloudflared-xrouter.service >/dev/null 2>&1; then
      echo "   tunnel xrouter: aktif"
    else
      warn "tunnel xrouter gagal start"
    fi
    # Service aktif belum berarti route benar (token tunnel salah tetap "active"
    # tapi domain 530). Cek domainnya langsung; 307/401 = route hidup.
    [ "$DRY" = "1" ] || echo "   domain xrouter : HTTP $(curl -s -o /dev/null -w '%{http_code}' --max-time 10 https://xrouter.nikonabena.my.id/ 2>/dev/null || echo 000) (307 = sehat, 530 = token/route tunnel salah)"
  fi
}

# ------------------------------------------------- cek terakhir: sudah bisa chat lagi?
final_check() {
  say "cek terakhir"
  local gw xr bot
  gw="$(systemctl --user is-active hermes-gateway 2>/dev/null || systemctl is-active hermes-gateway 2>/dev/null || echo unknown)"
  echo "   gateway hermes : $gw"
  xr="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://127.0.0.1:20128/v1/models 2>/dev/null || echo 000)"
  echo "   xrouter lokal  : HTTP $xr (port 20128)"
  [ -f /etc/systemd/system/cloudflared-xrouter.service ] && \
    echo "   tunnel xrouter : $(systemctl is-active cloudflared-xrouter 2>/dev/null || echo unknown)"
  bot="$(grep -E '^TELEGRAM_BOT_TOKEN=' "$HERMES_HOME/.env" 2>/dev/null | head -1 | cut -d= -f2- | tr -d "\"' " || true)"
  if [ -n "$bot" ]; then
    curl -s --max-time 10 "https://api.telegram.org/bot${bot}/getMe" 2>/dev/null | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin); r = d.get('result', {})
    print('   telegram bot   : @%s (%s)' % (r.get('username'), r.get('first_name')) if d.get('ok') else '   telegram bot   : GAGAL — token tidak valid')
except Exception:
    print('   telegram bot   : tidak bisa dicek')
" 2>/dev/null || echo "   telegram bot   : tidak bisa dicek"
  fi
  un="$(journalctl -u xrouter --since '-5min' --no-pager 2>/dev/null | grep -c 'Failed to unseal' || true)"
  if [ "${un:-0}" != "0" ]; then
    echo "   peringatan     : $un error buka kredensial xrouter — apikey perlu dimasukkan ulang"
  fi
  echo
  if [ "$gw" = "active" ]; then
    echo "   SIAP — kirim pesan ke bot Telegram kamu, sudah nyambung."
  else
    echo "   Gateway belum active: systemctl --user status hermes-gateway"
  fi
}

# ---------------------------------------------------------------- parser link Drive
drive_id() {
  local s="$1"
  case "$s" in
    *drive.google.com/file/d/*) s="${s#*file/d/}"; printf '%s' "${s%%/*}"; return 0 ;;
    *id=*)                      s="${s#*id=}";      printf '%s' "${s%%&*}";  return 0 ;;
    *drive.usercontent.google.com/download/*) s="${s#*download/}"; printf '%s' "${s%%/*}"; return 0 ;;
  esac
  if printf '%s' "$s" | grep -Eq '^[A-Za-z0-9_-]{20,}$'; then printf '%s' "$s"; return 0; fi
  return 1
}
is_url() { printf '%s' "$1" | grep -Eq '^https?://'; }

selftest() {
  local id
  id="$(drive_id 'https://drive.google.com/file/d/1AbCdEfGhIjKlMnOpQrStUvWxYz1234567/view?usp=drive_link')"
  [ "$id" = "1AbCdEfGhIjKlMnOpQrStUvWxYz1234567" ] || die "selftest: file/d/ gagal"
  id="$(drive_id 'https://drive.google.com/open?id=1AbCdEfGhIjKlMnOpQrStUvWxYz1234567')"
  [ "$id" = "1AbCdEfGhIjKlMnOpQrStUvWxYz1234567" ] || die "selftest: open?id= gagal"
  id="$(drive_id 'https://drive.google.com/uc?export=download&id=1AbCdEfGhIjKlMnOpQrStUvWxYz1234567')"
  [ "$id" = "1AbCdEfGhIjKlMnOpQrStUvWxYz1234567" ] || die "selftest: id= gagal"
  id="$(drive_id '1AbCdEfGhIjKlMnOpQrStUvWxYz1234567')"
  [ "$id" = "1AbCdEfGhIjKlMnOpQrStUvWxYz1234567" ] || die "selftest: ID mentah gagal"
  drive_id 'https://example.com/archive.tar.gz' && die "selftest: URL biasa harus ditolak"
  echo "boot.sh selftest OK (parser link Drive)"
}

# ---------------------------------------------------------------- argumen
while [ $# -gt 0 ]; do
  case "$1" in
    --mode)   MODE="${2:-}";   shift 2 ;;
    --source) SOURCE="${2:-}"; shift 2 ;;
    --code)   GD_CODE="${2:-}"; shift 2 ;;
    --link)   LINK="${2:-}"; SOURCE="link"; shift 2 ;;
    --pass)   ROOT_PASS="${2:-}"; shift 2 ;;
    --dest)   TMP_ARCH="${2:-/root}"; shift 2 ;;
    --fast)   DO_UPGRADE=0; DO_TOOLS=0; shift ;;
    --fix-xrouter) FIX_XR=1; shift ;;
    --dry)    DRY=1; shift ;;
    --no-upgrade) DO_UPGRADE=0; shift ;;
    --no-apt)     DO_APT=0; shift ;;
    --no-tools)   DO_TOOLS=0; shift ;;
    --no-cron)    DO_CRON=0; shift ;;
    --reset-state) RESET_STATE=1; shift ;;
    --selftest) selftest; exit 0 ;;
    -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "argumen tak dikenal: $1 (pakai --help)" ;;
  esac
done

[ "$(id -u)" = "0" ] || die "jalankan sebagai root"

if [ "$FIX_XR" = "1" ]; then setup_xrouter; final_check; exit 0; fi

# `curl ... | bash` memakai stdin untuk script -> menu tak bisa baca input.
if [ ! -t 0 ] && [ -z "$MODE" ] && [ -z "$LINK" ]; then
  exec </dev/tty 2>/dev/null || die "tidak bisa baca input. Pakai: bash <(curl -fsSL <url>)  — atau: --mode ... --source login"
fi

# ---------------------------------------------------------------- menu
if [ -z "$MODE" ]; then
  cat <<'BANNER'

  ==============================================
   RESTORE VPS BARU   (hermes + xrouter / root)
  ==============================================
   1) Hermes + xrouter   (langsung bisa chat lagi)
   2) /root saja
   3) Keduanya
   9) Keluar
BANNER
  printf '  Pilih [1/2/3/9]: '; read -r c
  case "$c" in
    1) MODE="hermes" ;; 2) MODE="root" ;; 3) MODE="both" ;; *) echo "batal."; exit 0 ;;
  esac
fi
case "$MODE" in hermes|root|both) ;; *) die "mode tidak valid: $MODE" ;; esac

if [ -z "$SOURCE" ]; then
  cat <<'BANNER'

   Sumber archive:
    1) Login Google sekali   (privat, tanpa share file — disarankan)
    2) Tempel link Drive     (file harus di-share "anyone with the link")
    3) Batalkan
BANNER
  printf '  Pilih [1/2/3]: '; read -r s
  case "$s" in 1) SOURCE="login" ;; 2) SOURCE="link" ;; *) echo "batal."; exit 0 ;; esac
fi

if [ "$SOURCE" = "link" ] && [ -z "$LINK" ]; then
  printf '  Tempel link/ID archive: '; read -r LINK
  [ -n "$LINK" ] || die "link kosong"
fi

if [ -z "$ROOT_PASS" ] && [ -t 0 ]; then
  printf '  Password root baru (kosongkan kalau tidak mau ubah): '; read -r -s ROOT_PASS; echo
fi
say "mode=$MODE  sumber=$SOURCE"

# ---------------------------------------------------------------- 0. state resume
# Langkah berat ditandai selesai -> run ulang setelah gagal tidak meng-install
# Hermes dua kali dan tidak menimpa restore yang sudah beres.
STATE_DIR="/root/hermes-backup/.boot-state"; mkdir -p "$STATE_DIR"
skip_if_done() {
  [ "$RESET_STATE" = "1" ] && return 1
  [ -f "$STATE_DIR/$1.done" ] || return 1
  echo "   SKIP $1 — sudah selesai di run sebelumnya (--reset-state untuk ulangi)"
  return 0
}
mark_done() { : > "$STATE_DIR/$1.done"; }
hermes_present() {
  command -v hermes >/dev/null 2>&1 && return 0
  local p
  for p in /root/.local/bin/hermes /root/.hermes/bin/hermes /usr/local/bin/hermes; do
    [ -x "$p" ] && return 0
  done
  return 1
}

# ---------------------------------------------------------------- 1. sistem
# ---------------------------------------------------------------- apt tahan-lock
# VPS baru: cloud-init / unattended-upgrades memegang lock apt selama beberapa menit.
# Dengan set -e, satu kegagalan lock mematikan seluruh boot.sh -> tunggu + retry.
apt_busy() { fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; }
apt_try() {
  local i w=0
  for i in 1 2 3; do
    if apt_busy; then
      echo "   apt sedang dipakai proses lain (cloud-init/unattended-upgrades) — menunggu maks 2 menit..."
      w=0
      while apt_busy && [ "$w" -lt 120 ]; do sleep 3; w=$((w+3)); done
    fi
    "$@" -o DPkg::Lock::Timeout=180 -o Acquire::Retries=3 && return 0
    sleep 5
  done
  return 1
}

if [ "$DO_APT" = "1" ] && ! skip_if_done apt; then
  say "apt update + paket dasar"
  systemctl stop apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
  if ! apt_try apt-get update -qq; then warn "apt update gagal (lock/jaringan) — dilanjut, paket mungkin sudah ada"; fi
  if ! apt_try apt-get install -y -qq curl ca-certificates unzip git jq sqlite3 python3 python3-pip \
          pigz openssh-client tmux >/dev/null; then
    warn "apt install gagal — dilanjut; tool yang kurang akan kelihatan di cek terakhir"
  fi
  if [ "$DO_UPGRADE" = "1" ]; then say "apt upgrade"; apt_try apt-get upgrade -y -qq >/dev/null || warn "apt upgrade dilewati"; fi
  mark_done apt
fi

if [ -n "$ROOT_PASS" ]; then
  say "set password root + izinkan login ssh pakai password"
  echo "root:${ROOT_PASS}" | chpasswd
  sed -i -E 's/^#?PermitRootLogin .*/PermitRootLogin yes/' /etc/ssh/sshd_config
  sed -i -E 's/^#?PasswordAuthentication .*/PasswordAuthentication yes/' /etc/ssh/sshd_config
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
fi

if ! command -v rclone >/dev/null; then
  say "install rclone"
  curl -fsSL https://rclone.org/install.sh -o /tmp/rclone-install.sh
  bash /tmp/rclone-install.sh >/dev/null    # WAJIB bash, bukan sh (dash: Syntax error)
  command -v rclone >/dev/null || die "rclone gagal terpasang"
fi

if [ "$MODE" != "root" ]; then
  export PATH="/root/.local/bin:/usr/local/bin:$PATH"
  if skip_if_done hermes || hermes_present; then
    echo "   Hermes: sudah terpasang — install dilewati"
  elif [ "$DRY" = "1" ]; then
    echo "   [dry] install Hermes"
  else
    say "install Hermes (sekali)"
    curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash
    hash -r 2>/dev/null || true
    hermes_present || die "install selesai tapi binary hermes tak ketemu — cek: ls -l /root/.local/bin"
    mark_done hermes
  fi
fi

# ---------------------------------------------------------------- 2. sumber archive
login_google() { # device flow: buka link + masukkan kode, tidak perlu paste apa pun
  local resp dcode ucode vurl interval tok rt at exp err
  say "login Google — buka link di bawah, masukkan kode, setujui"
  mkdir -p "$(dirname "$RCLONE_CONF")"; chmod 700 "$(dirname "$RCLONE_CONF")"
  resp="$(curl -s -X POST https://oauth2.googleapis.com/device/code -d client_id="$CLIENT_ID" -d scope="$SCOPE")"
  dcode="$(printf '%s' "$resp" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("device_code",""))' 2>/dev/null || true)"
  ucode="$(printf '%s' "$resp" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("user_code",""))' 2>/dev/null || true)"
  vurl="$(printf '%s'  "$resp" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("verification_url","https://www.google.com/device"))' 2>/dev/null || true)"
  interval="$(printf '%s' "$resp" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("interval",5))' 2>/dev/null || echo 5)"
  [ -n "$dcode" ] && [ -n "$ucode" ] || die "gagal minta device code ke Google: $resp"
  printf '\n   BUKA : %s\n   KODE : %s\n\n' "${vurl:-https://www.google.com/device}" "$ucode"
  while :; do
    sleep "$((interval + 1))"
    tok="$(curl -s -X POST https://oauth2.googleapis.com/token \
           -d client_id="$CLIENT_ID" -d client_secret="$CLIENT_SECRET" \
           -d device_code="$dcode" -d grant_type=urn:ietf:params:oauth:grant-type:device_code)"
    rt="$(printf '%s' "$tok" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("refresh_token",""))' 2>/dev/null || true)"
    at="$(printf '%s' "$tok" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("access_token",""))' 2>/dev/null || true)"
    if [ -n "$rt" ] && [ -n "$at" ]; then
      exp="$(printf '%s' "$tok" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("expires_in",3600))' 2>/dev/null || echo 3600)"
      python3 - "$RCLONE_CONF" "$CLIENT_ID" "$CLIENT_SECRET" "$rt" "$at" "$exp" <<'PY'
import json, sys, datetime
conf, cid, csec, rt, at, exp = sys.argv[1:7]
token = {"access_token": at, "token_type": "Bearer", "refresh_token": rt,
         "expiry": (datetime.datetime.utcnow() + datetime.timedelta(seconds=int(exp) - 60)).isoformat() + "Z"}
open(conf, "w").write("[gdrive]\ntype = drive\nscope = drive.file\nclient_id = %s\nclient_secret = %s\ntoken = %s\n"
                       % (cid, csec, json.dumps(token)))
PY
      chmod 600 "$RCLONE_CONF"
      echo "   login OK -> $RCLONE_CONF"
      return 0
    fi
    err="$(printf '%s' "$tok" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("error",""))' 2>/dev/null || true)"
    case "$err" in
      authorization_pending|slow_down|"") printf '   menunggu persetujuan...\n' ;;
      access_denied) die "login ditolak di browser" ;;
      expired_token) die "kode kedaluwarsa — jalankan ulang" ;;
      *) die "login gagal ($err). Pakai opsi 2 (tempel link) atau login rclone manual." ;;
    esac
  done
}

# Tukar URL gagal (http://127.0.0.1:53682/?code=...) jadi refresh token.
# Dipakai karena device-flow TIDAK bisa untuk client tipe Desktop app.
exchange_code() { # $1 = URL yang user copy dari address bar
  local url="$1" code rt at exp conf="${RCLONE_CONF:-/root/.config/rclone/rclone.conf}"
  code="$(printf '%s' "$url" | sed -n 's/.*[?&]code=\([^&]*\).*/\1/p')"
  [ -n "$code" ] || die "URL tidak memuat ?code= — salin ulang URL lengkap dari address bar"
  local tok
  tok="$(curl -s -X POST https://oauth2.googleapis.com/token \
        -d client_id="$CLIENT_ID" -d client_secret="$CLIENT_SECRET" \
        -d code="$code" -d grant_type=authorization_code \
        --data-urlencode "redirect_uri=http://127.0.0.1:53682/")"
  rt="$(printf '%s' "$tok" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("refresh_token",""))' 2>/dev/null || true)"
  at="$(printf '%s' "$tok" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("access_token",""))' 2>/dev/null || true)"
  exp="$(printf '%s' "$tok" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("expires_in",3600))' 2>/dev/null || echo 3600)"
  [ -n "$rt" ] && [ -n "$at" ] || die "tukar code gagal: $tok"
  mkdir -p "$(dirname "$conf")"; chmod 700 "$(dirname "$conf")"
  python3 - "$conf" "$CLIENT_ID" "$CLIENT_SECRET" "$rt" "$at" "$exp" <<'PY'
import json, sys, datetime
conf, cid, csec, rt, at, exp = sys.argv[1:7]
tok = {"access_token": at, "token_type": "Bearer", "refresh_token": rt,
       "expiry": (datetime.datetime.utcnow() + datetime.timedelta(seconds=int(exp) - 60)).isoformat() + "Z"}
open(conf, "w").write("[gdrive]\ntype = drive\nscope = drive.file\nclient_id = %s\nclient_secret = %s\ntoken = %s\n"
                      % (cid, csec, json.dumps(tok)))
PY
  chmod 600 "$conf"
  say "token Drive tersimpan -> $conf"
}

consent_url() { # cetak URL consent untuk client Desktop app
  printf 'https://accounts.google.com/o/oauth2/auth?client_id=%s&redirect_uri=http%%3A%%2F%%2F127.0.0.1%%3A53682%%2F&response_type=code&scope=https%%3A%%2F%%2Fwww.googleapis.com%%2Fauth%%2Fdrive.file&access_type=offline&prompt=consent\n' "$CLIENT_ID"
}

ensure_remote() { # kredensial Drive: kalau belum ada, tampilkan consent URL lalu minta URL hasil
  rclone --config "$RCLONE_CONF" lsf "$REMOTE:$HOURLY_DIR/" >/dev/null 2>&1 && return 0
  if [ -n "${GD_CODE:-}" ]; then exchange_code "$GD_CODE"; fi
  if [ -n "${GD_CODE:-}" ] && rclone --config "$RCLONE_CONF" lsf "$REMOTE:$HOURLY_DIR/" >/dev/null 2>&1; then return 0; fi
  say "belum ada kredensial Drive yang sah"
  echo "   Buka URL ini di browser, setujui, lalu SALIN url 127.0.0.1 yang gagal dibuka:"
  echo "   $(consent_url)"
  if [ -t 0 ]; then
    printf '   tempel URL di sini (kosongkan untuk batal): '
    read -r u || u=""
    [ -n "$u" ] || return 1
    exchange_code "$u"
    rclone --config "$RCLONE_CONF" lsf "$REMOTE:$HOURLY_DIR/" >/dev/null 2>&1
  else
    say "jalankan ulang dengan: --code '<URL 127.0.0.1 yang kamu copy>'"
    return 1
  fi
}

pull_via_rclone() {
  local pat="$1"
  say "unduh archive dari $REMOTE: $pat"
  rclone --config "$RCLONE_CONF" copy "$REMOTE:$HOURLY_DIR/" "$TMP_ARCH/" \
      --include "$pat" --include "${pat%.tar.gz}.sha256" --stats-one-line 2>&1 | tail -2
}

pull_via_link() {
  local link="$1" id
  if id="$(drive_id "$link")"; then
    command -v gdown >/dev/null || { pip3 install -q --break-system-packages gdown 2>/dev/null || pip3 install -q gdown; }
    ( cd "$TMP_ARCH" && gdown -q "$id" ) || die "gdown gagal — file harus di-share 'anyone with the link'"
  elif is_url "$link"; then
    ( cd "$TMP_ARCH" && curl -fL --retry 3 -O "$link" )
  else
    die "link tidak dikenali: $link"
  fi
}

mkdir -p "$TMP_ARCH"
need_hermes=0; need_root=0
{ [ "$MODE" = "hermes" ] || [ "$MODE" = "both" ]; } && need_hermes=1
{ [ "$MODE" = "root" ]   || [ "$MODE" = "both" ]; } && need_root=1

if [ "$SOURCE" = "login" ]; then
  case "$REMOTE" in
    gdrive*) ensure_remote ;;
    *)   if [ ! -s "$RCLONE_CONF" ] || ! rclone --config "$RCLONE_CONF" lsf "$REMOTE:$HOURLY_DIR/" >/dev/null 2>&1; then
           login_google
         fi ;;
  esac
  say "isi folder $REMOTE:"
  rclone --config "$RCLONE_CONF" lsf "$REMOTE:$HOURLY_DIR/" | sed 's/^/   /'
  [ "$need_hermes" = "1" ] && pull_via_rclone 'hermes-backup-*.tar.gz'
  [ "$need_root" = "1" ]   && pull_via_rclone 'root-backup-*.tar.gz'
else
  say "unduh via link"
  if [ "$need_hermes" = "1" ]; then pull_via_link "$LINK"; fi
  if [ "$need_root" = "1" ]; then
    if [ "$MODE" = "both" ] && [ -t 0 ]; then printf '  Tempel link archive root: '; read -r LINK2; else LINK2="$LINK"; fi
    [ -n "$LINK2" ] || die "link root kosong"
    pull_via_link "$LINK2"
  fi
fi

H_ARCH="$(ls -1t "$TMP_ARCH"/hermes-backup-*.tar.gz 2>/dev/null | head -1 || true)"
R_ARCH="$(ls -1t "$TMP_ARCH"/root-backup-*.tar.gz   2>/dev/null | head -1 || true)"
if [ "$need_hermes" = "1" ]; then [ -n "$H_ARCH" ] || die "archive hermes tidak ada di $TMP_ARCH"; fi
if [ "$need_root" = "1" ];   then [ -n "$R_ARCH" ] || die "archive root tidak ada di $TMP_ARCH"; fi

# ---------------------------------------------------------------- 3. restore
if [ -n "$H_ARCH" ] && ! skip_if_done restore-hermes; then
  say "restore HERMES + xrouter: $(basename "$H_ARCH") ($(du -h "$H_ARCH" | cut -f1))"
  cd "$TMP_ARCH"; tar -xzf "$H_ARCH" restore.sh
  bash restore.sh "$H_ARCH" || die "restore hermes gagal — ulangi: bash boot.sh --mode hermes"
  cd /root
  mark_done restore-hermes
fi
if [ -n "$R_ARCH" ] && ! skip_if_done restore-root; then
  say "restore ROOT: $(basename "$R_ARCH") ($(du -h "$R_ARCH" | cut -f1))"
  if [ -f /root/hermes-backup/restore.sh ]; then
    bash /root/hermes-backup/restore.sh "$R_ARCH"
  else
    tar -xzf "$R_ARCH" -C /
    echo "ROOT_RESTORE_OK $(basename "$R_ARCH")"
  fi
  mark_done restore-root
fi

# ---------------------------------------------------------------- 4. tool, xrouter, jadwal
if [ "$DO_TOOLS" = "1" ] && [ -f /root/hermes-backup/setup-tools.sh ] && ! skip_if_done tools; then
  say "pasang tool pendukung (nvm/node, python, chrome, camoufox, venv, node_modules)"
  if bash /root/hermes-backup/setup-tools.sh; then mark_done tools
  else warn "ada bagian setup-tools.sh yang gagal — cek /root/hermes-backup/setup-tools.log (ulangi: --mode $MODE)"; fi
fi

if [ -d /opt/xrouter ] && ! skip_if_done xrouter; then
  if setup_xrouter; then mark_done xrouter
  else warn "xrouter belum hidup — ulangi: bash boot.sh --fix-xrouter"; fi
fi

if [ "$DO_CRON" = "1" ] && [ -f /root/hermes-backup/crontab.txt ] && ! skip_if_done cron; then
  say "hidupkan jadwal backup (hanya baris yang targetnya ada)"
  TMPCRON="$(mktemp)"; echo "TZ=Asia/Jakarta" > "$TMPCRON"
  while IFS= read -r line; do
    case "$line" in ''|'#'*|'TZ='*) continue ;; esac
    target="$(printf '%s' "$line" | sed -E 's/^([^ ]+ +){5}//; s/^(cd [^ ]+ && )?//; s/ .*//')"
    case "$target" in
      /root/*) if [ -e "$target" ]; then echo "$line" >> "$TMPCRON"; else warn "dilewati (target hilang): $target"; fi ;;
      *) echo "$line" >> "$TMPCRON" ;;
    esac
  done < /root/hermes-backup/crontab.txt
  crontab "$TMPCRON" && { echo "   crontab dipasang ($(grep -c '' "$TMPCRON") baris)"; mark_done cron; }
  rm -f "$TMPCRON"
fi

if [ "$MODE" != "root" ]; then
  say "pastikan gateway Hermes jalan"
  loginctl enable-linger root >/dev/null 2>&1 || true
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  if ! systemctl --user cat hermes-gateway >/dev/null 2>&1; then
    warn "unit hermes-gateway belum ada — jalankan: hermes gateway install"
  else
    systemctl --user enable hermes-gateway >/dev/null 2>&1 || true
    GWST="$(systemctl --user is-active hermes-gateway 2>/dev/null || true)"
    if [ "$GWST" != "active" ]; then
      systemctl --user start hermes-gateway >/dev/null 2>&1 || true
      sleep 3
    fi
    echo "   gateway hermes: $(systemctl --user is-active hermes-gateway 2>/dev/null || echo unknown)"
  fi
fi

final_check

cat <<EOF

=====================================================================
 SELESAI  (mode=$MODE  sumber=$SOURCE)
   archive       : $(basename "${H_ARCH:-tidak dipakai}") / $(basename "${R_ARCH:-tidak dipakai}")
   kurang tool?  : bash /root/hermes-backup/setup-tools.sh   lalu  bash boot.sh --fix-xrouter
   log backup    : tail -f /root/hermes-backup/backup.log
   hapus archive : rm -f /root/{hermes,root}-backup-*.tar.gz
=====================================================================
EOF
