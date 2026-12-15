#!/bin/zsh
# Start the self-hosted Velxio OSS (frontend + backend).
set -u
cd "$(dirname "$0")"
mkdir -p .run

# libqemu (ESP32/ESP32-C3) links against the conda-forge glib/pixman/libgcrypt/slirp
export DYLD_LIBRARY_PATH="${VELXIO_RHV_LIB:-$HOME/.local/rhv-build/lib}${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"
export DYLD_FALLBACK_LIBRARY_PATH="${VELXIO_RHV_LIB:-$HOME/.local/rhv-build/lib}${DYLD_FALLBACK_LIBRARY_PATH:+:$DYLD_FALLBACK_LIBRARY_PATH}"

if curl -s -m 2 http://127.0.0.1:8001/health >/dev/null 2>&1; then
  echo "backend already running"
else
  echo "starting backend (first start can take ~1-2 min)..."
  (cd backend && nohup ./venv/bin/uvicorn app.main:app --host 127.0.0.1 --port 8001 \
    > ../.run/backend.log 2>&1 & echo $! > ../.run/backend.pid)
fi

if curl -s -m 2 http://127.0.0.1:5173/ >/dev/null 2>&1; then
  echo "frontend already running"
else
  echo "starting frontend..."
  (cd frontend && nohup npm run dev -- --host 127.0.0.1 \
    > ../.run/frontend.log 2>&1 & echo $! > ../.run/frontend.pid)
fi

for i in {1..36}; do
  sleep 5
  if curl -s -m 2 http://127.0.0.1:8001/health >/dev/null 2>&1 \
     && curl -s -m 2 http://127.0.0.1:5173/ >/dev/null 2>&1; then
    echo "Velxio is ready: http://127.0.0.1:5173/"
    open http://127.0.0.1:5173/
    exit 0
  fi
done

echo "Still starting. Check .run/backend.log and .run/frontend.log"
exit 1
