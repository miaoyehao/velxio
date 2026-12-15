#!/bin/zsh
# Stop the self-hosted Velxio OSS.
cd "$(dirname "$0")"
for name in backend frontend; do
  pidfile=".run/$name.pid"
  if [ -f "$pidfile" ]; then
    pid=$(cat "$pidfile")
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null
      echo "stopped $name (pid $pid)"
    else
      echo "$name was not running"
    fi
    rm -f "$pidfile"
  else
    echo "no pidfile for $name"
  fi
done
