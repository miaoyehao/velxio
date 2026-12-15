#!/bin/zsh
# Start the local Velxio server without opening a browser.
# Called by the macOS app; exits 0 once http://127.0.0.1:5173 answers.
set -u
cd "$(dirname "$0")" || exit 1
mkdir -p .run

export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export DYLD_LIBRARY_PATH="${VELXIO_RHV_LIB:-$HOME/.local/rhv-build/lib}${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
export DYLD_FALLBACK_LIBRARY_PATH="${VELXIO_RHV_LIB:-$HOME/.local/rhv-build/lib}${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}"

if ! curl -s -m 2 http://127.0.0.1:8001/health >/dev/null 2>&1; then
  (cd backend && nohup ./venv/bin/uvicorn app.main:app --host 127.0.0.1 --port 8001 \
    > ../.run/backend.log 2>&1 & echo $! > ../.run/backend.pid)
fi

if ! curl -s -m 2 http://127.0.0.1:5173/ >/dev/null 2>&1; then
  (cd frontend && nohup ./node_modules/.bin/vite --host 127.0.0.1 \
    > ../.run/frontend.log 2>&1 & echo $! > ../.run/frontend.pid)
fi

for i in {1..60}; do
  if curl -s -m 2 http://127.0.0.1:8001/health >/dev/null 2>&1 \
     && curl -s -m 2 http://127.0.0.1:5173/ >/dev/null 2>&1; then
    exit 0
  fi
  sleep 2
done
exit 1
