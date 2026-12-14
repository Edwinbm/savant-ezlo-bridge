#!/bin/bash
# rubi_direct.sh: lanza rubi_server.rb (Script Bridge) y espera a que abra sus puertos.
# Requiere rubi_server.rb en el mismo directorio.

RUBY="${RUBY:-/usr/bin/ruby}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SERVER_SCRIPT="$SCRIPT_DIR/rubi_server.rb"
LOG="${RUBI_LOG:-/tmp/rubi_direct.log}"
STDOUT_LOG="/tmp/rubi_server_stdout.log"
P_CONTROL="${RUBI_PORT_CONTROL:-25809}"
P_SCRIPT="${RUBI_PORT_SCRIPT:-25768}"

echo "=== rubi_direct.sh ==="
if [ ! -f "$SERVER_SCRIPT" ]; then
  echo "❌ No se encuentra rubi_server.rb en $SCRIPT_DIR"
  exit 1
fi
echo "✅ Ruby:   $RUBY ($("$RUBY" --version 2>&1 | head -1))"
echo "✅ Script: $SERVER_SCRIPT"

echo "Deteniendo instancias anteriores del bridge..."
# Solo procesos del bridge: no se matan procesos ajenos que usen los puertos
pkill -f "rubi_server.rb" 2>/dev/null || true
pkill -x "rubi_direct" 2>/dev/null || true
sleep 1
: > "$LOG"

echo "Lanzando servidor..."
RUBI_LOG="$LOG" nohup "$RUBY" "$SERVER_SCRIPT" > "$STDOUT_LOG" 2>&1 &
echo "✅ PID: $!"

echo -n "Esperando puertos $P_CONTROL y $P_SCRIPT"
for _ in $(seq 1 15); do
  sleep 1
  if lsof -iTCP:"$P_CONTROL" -sTCP:LISTEN >/dev/null 2>&1 && lsof -iTCP:"$P_SCRIPT" -sTCP:LISTEN >/dev/null 2>&1; then
    echo ""
    echo "✅ Puertos $P_CONTROL y $P_SCRIPT activos."
    echo "   En Savant System Monitor: selecciona el componente M2 → Connect"
    exit 0
  fi
  echo -n "."
done

echo ""
echo "❌ Tiempo agotado esperando los puertos"
echo "--- Log ---";    cat "$LOG" 2>/dev/null || echo "(vacío)"
echo "--- stdout ---"; cat "$STDOUT_LOG" 2>/dev/null || echo "(vacío)"
exit 1
