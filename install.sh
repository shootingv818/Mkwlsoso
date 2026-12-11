#!/usr/bin/env bash
# =============================================================================
# Mkwlsoso - full installer for a RAW server (Ubuntu/Debian or RHEL family)
#
# Installs every prerequisite, builds the virtualenv, installs the Python
# dependencies + Chromium (Playwright), writes .env, sets up Xvfb (:99) and a
# systemd service, then runs a quick health check.
#
# USAGE (from inside the cloned repo):
#   API_ID=... API_HASH=... BOT_TOKEN=... OWNER_ID=... bash install.sh
#
# If you omit the 4 values and run in a terminal, the script asks for them.
# Secrets are written only to ./.env (which is gitignored) - never committed.
#
# Toggles:
#   SKIP_BROWSER=1   do not download Chromium (~450MB; bridge engine needs it)
#   SKIP_SERVICE=1   do not install/enable the systemd services
#   SKIP_SWAP=1      do not create the 2G swapfile (swap helps on ~1GB RAM)
# =============================================================================
set -uo pipefail

# ---- values for .env (taken from the environment, else asked for) -----------
API_ID="${API_ID:-}"
API_HASH="${API_HASH:-}"
BOT_TOKEN="${BOT_TOKEN:-}"
OWNER_ID="${OWNER_ID:-}"

SKIP_BROWSER="${SKIP_BROWSER:-0}"
SKIP_SERVICE="${SKIP_SERVICE:-0}"
SKIP_SWAP="${SKIP_SWAP:-0}"

say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[x] %s\033[0m\n' "$*"; exit 1; }

SUDO=""; [ "$(id -u)" -ne 0 ] && SUDO="sudo"

# ---- locate the project (run from inside the repo) --------------------------
DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR" || die "cannot cd into $DIR"
[ -f run_bot.py ] || die "run_bot.py not found - run this script from the repo root"
VENV="$DIR/.venv"
ENV_FILE="$DIR/.env"
RUN_USER="${SUDO_USER:-$(id -un)}"

say "0) System"
echo "dir    : $DIR"
echo "user   : $RUN_USER"
echo "kernel : $(uname -srm)"
. /etc/os-release 2>/dev/null && echo "distro : ${PRETTY_NAME:-unknown}"
echo "cpu    : $(nproc) core(s)"
free -m 2>/dev/null | head -2 || true

# ---- swap (helps the bridge/Chromium path on a ~1GB box) --------------------
if [ "$SKIP_SWAP" != "1" ]; then
  say "1) Swap"
  if swapon --show 2>/dev/null | grep -q .; then
    echo "swap already present"; swapon --show
  else
    SW=/swapfile
    $SUDO fallocate -l 2G "$SW" 2>/dev/null \
      || $SUDO dd if=/dev/zero of="$SW" bs=1M count=2048 status=none
    $SUDO chmod 600 "$SW" && $SUDO mkswap -q "$SW" && $SUDO swapon "$SW" \
      && echo "2G swap enabled" || warn "swap setup skipped (no permission?)"
    grep -q "$SW" /etc/fstab 2>/dev/null \
      || echo "$SW none swap sw 0 0" | $SUDO tee -a /etc/fstab >/dev/null 2>&1 || true
  fi
else
  echo "1) Swap - skipped (SKIP_SWAP=1)"
fi

# ---- system packages --------------------------------------------------------
say "2) System packages (python, build tools, sqlite, xvfb ...)"
APT="git curl ca-certificates build-essential python3 python3-pip python3-venv \
python3-dev libffi-dev libssl-dev zlib1g-dev sqlite3 jq tmux tzdata xvfb"
RPM="git curl ca-certificates gcc gcc-c++ make python3 python3-pip python3-devel \
libffi-devel openssl-devel zlib-devel sqlite jq tmux tzdata xorg-x11-server-Xvfb"
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  $SUDO apt-get update -qq && $SUDO apt-get install -y -qq --no-install-recommends $APT \
    || die "apt-get install failed"
elif command -v dnf >/dev/null 2>&1; then
  $SUDO dnf install -y -q $RPM || die "dnf install failed"
elif command -v yum >/dev/null 2>&1; then
  $SUDO yum install -y -q $RPM || die "yum install failed"
else
  die "no supported package manager (apt/dnf/yum) found"
fi
echo "python : $(python3 -V 2>&1)"

# ---- virtualenv + python deps ----------------------------------------------
say "3) Virtualenv + Python dependencies"
python3 -m venv "$VENV" || die "venv creation failed"
# shellcheck disable=SC1091
. "$VENV/bin/activate"
export PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1 PYTHONDONTWRITEBYTECODE=1
python -m pip install -q -U pip setuptools wheel || warn "pip self-upgrade failed"
[ -f requirements.txt ] || die "requirements.txt missing"
pip install -q -r requirements.txt || die "pip install -r requirements.txt failed"
# Optional web-portal deps (not in requirements.txt). Best-effort: the portal is
# OFF by default, so a failure here must not abort the install.
pip install -q fastapi "uvicorn[standard]" httpx 2>/dev/null \
  && echo "portal deps installed (fastapi/uvicorn/httpx)" \
  || warn "portal deps skipped (portal stays off - fine unless you enable it)"
python - <<'PY'
import importlib
for m in ("telethon", "playwright"):
    try:
        importlib.import_module(m); print(f"  ok  import {m}")
    except Exception as e:
        print(f"  --  import {m}: {e}")
PY

# ---- Chromium for the bridge engine ----------------------------------------
OS_CHROME=""
if [ "$SKIP_BROWSER" != "1" ]; then
  say "4) Chromium for Playwright (~450MB, needed for the bridge engine)"
  if python -m playwright install --with-deps chromium; then
    echo "Playwright Chromium installed"
  else
    warn "Playwright could not download Chromium (geo-block or network)."
    warn "Falling back to the operating system's Chromium."
    if command -v apt-get >/dev/null 2>&1; then
      $SUDO apt-get install -y -qq chromium 2>/dev/null \
        || $SUDO apt-get install -y -qq chromium-browser 2>/dev/null || true
    elif command -v dnf >/dev/null 2>&1; then
      $SUDO dnf install -y -q chromium 2>/dev/null || true
    elif command -v yum >/dev/null 2>&1; then
      $SUDO yum install -y -q chromium 2>/dev/null || true
    fi
    OS_CHROME="$(command -v chromium || command -v chromium-browser || true)"
    if [ -n "$OS_CHROME" ]; then
      echo "using OS Chromium at $OS_CHROME"
    else
      warn "no OS Chromium found either - the bridge engine cannot start until a browser exists"
    fi
  fi
else
  echo "4) Chromium - skipped (SKIP_BROWSER=1)"
fi

# ---- .env -------------------------------------------------------------------
say "5) .env configuration"
py_set_env() {  # py_set_env KEY VALUE  -> set/replace KEY in .env, robustly
  python3 - "$ENV_FILE" "$1" "$2" <<'PY'
import os, sys
path, key, val = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path, encoding="utf-8").read().splitlines() if os.path.exists(path) else []
out, found = [], False
for ln in lines:
    if ln.lstrip().startswith(key + "="):
        out.append(f"{key}={val}"); found = True
    else:
        out.append(ln)
if not found:
    out.append(f"{key}={val}")
open(path, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
}

if [ ! -f "$ENV_FILE" ]; then
  cp .env.example "$ENV_FILE" && echo ".env created from .env.example"
else
  echo ".env already exists - updating only the keys you provided"
fi

# Ask for any of the 4 required values that were not passed in (only if a TTY).
for var in API_ID API_HASH BOT_TOKEN OWNER_ID; do
  if [ -z "${!var}" ] && [ -t 0 ]; then
    read -r -p "  enter $var: " "$var"
  fi
done

[ -n "$API_ID" ]    && py_set_env API_ID    "$API_ID"    && echo "  set API_ID"
[ -n "$API_HASH" ]  && py_set_env API_HASH  "$API_HASH"  && echo "  set API_HASH"
[ -n "$BOT_TOKEN" ] && py_set_env BOT_TOKEN "$BOT_TOKEN" && echo "  set BOT_TOKEN"
[ -n "$OWNER_ID" ]  && py_set_env OWNER_ID  "$OWNER_ID"  && echo "  set OWNER_ID"
# If Playwright's browser could not be downloaded, use the OS Chromium instead.
[ -n "$OS_CHROME" ] && py_set_env MKWL_CHROME_PATH "$OS_CHROME" && echo "  set MKWL_CHROME_PATH=$OS_CHROME"

# You said you do NOT want the Telegram log group -> keep it off.
py_set_env MKWL_LOG_GROUP_ENABLED 0 && echo "  log group disabled"
# Server has no real screen: Xvfb (:99) provides the display for the browser.
py_set_env HEADED 1 >/dev/null

# ---- systemd services (Xvfb + bot) -----------------------------------------
if [ "$SKIP_SERVICE" != "1" ] && [ -d /run/systemd/system ]; then
  say "6) systemd services (xvfb + mkwlsoso-bot)"

  $SUDO tee /etc/systemd/system/xvfb.service >/dev/null <<EOF
[Unit]
Description=Xvfb virtual framebuffer on :99
After=network.target

[Service]
ExecStart=/usr/bin/Xvfb :99 -screen 0 1280x900x24 -nolisten tcp
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

  $SUDO tee /etc/systemd/system/mkwlsoso-bot.service >/dev/null <<EOF
[Unit]
Description=Mkwlsoso Eitaa Telegram control bot
After=network-online.target xvfb.service
Wants=network-online.target xvfb.service

[Service]
Type=simple
User=$RUN_USER
WorkingDirectory=$DIR
Environment=DISPLAY=:99
Environment=PYTHONUNBUFFERED=1
ExecStart=$VENV/bin/python $DIR/run_bot.py
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

  $SUDO systemctl daemon-reload
  $SUDO systemctl enable --now xvfb.service        || warn "could not start xvfb.service"
  $SUDO systemctl enable --now mkwlsoso-bot.service || warn "could not start mkwlsoso-bot.service"
  echo "services installed and started"
else
  echo "6) systemd services - skipped"
fi

# ---- health check -----------------------------------------------------------
say "7) Health check"
# config loads .env and validates the 4 required values (no secrets printed).
"$VENV/bin/python" - <<'PY' || warn "config smoke test reported a problem"
import config as c
cfg = c.config
print(f"  API_ID set    : {bool(cfg.API_ID)}")
print(f"  API_HASH set  : {bool(cfg.API_HASH)}")
print(f"  BOT_TOKEN set : {bool(cfg.BOT_TOKEN)}")
print(f"  OWNER_ID      : {cfg.OWNER_ID or 'MISSING'}")
print(f"  log group     : {'on' if cfg.LOG_GROUP_ENABLED and cfg.LOG_GROUP_ID else 'off'}")
PY
echo "  running one offline test suite ..."
"$VENV/bin/python" -m bot.tests.test_bot_logic >/dev/null 2>&1 \
  && echo "  ok  bot.tests.test_bot_logic passed" \
  || warn "bot.tests.test_bot_logic failed - check manually"

say "DONE"
cat <<EOF
project : $DIR
venv    : $VENV
env     : $ENV_FILE   (gitignored)

Run it:
  - under systemd : sudo systemctl status mkwlsoso-bot
                    journalctl -u mkwlsoso-bot -f        # live logs
  - by hand       : source $VENV/bin/activate
                    DISPLAY=:99 python run_bot.py

Then open your bot in Telegram and send /start from the owner account.
EOF
