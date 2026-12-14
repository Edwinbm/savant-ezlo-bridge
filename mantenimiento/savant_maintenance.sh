#!/bin/bash
# =============================================================
# savant_maintenance.sh
# Mantenimiento automático del Savant Pro Host (Mac mini)
#
# FUNCIONES:
#   1. soft_reboot — Reinicia solo el software RacePoint OS (como Soft Reboot en UI)
#   2. restart     — Hard reboot del host completo
#   3. monitor     — Monitoreo continuo: reinicia por pressure/swap/cpu/semanal
#   4. status      — Muestra estado actual del sistema
#   5. install     — Instala el servicio de monitoreo como LaunchDaemon
#   6. uninstall   — Elimina el servicio
#
# USO DESDE SAVANT BLUEPRINT:
#   Soft Reboot: /usr/local/savant-maintenance/savant_maintenance.sh soft_reboot
#   Hard Reboot: /usr/local/savant-maintenance/savant_maintenance.sh restart
#
# USO MANUAL:
#   chmod +x savant_maintenance.sh
#   ./savant_maintenance.sh status
#   ./savant_maintenance.sh monitor   (en background)
# =============================================================

# ── CONFIGURACIÓN ─────────────────────────────────────────────
# Memoria RAM % eliminada como métrica — macOS siempre la llena con cache
# Indicadores reales de presión del sistema:
PRESSURE_WARN="warn"      # Reiniciar si memory_pressure llega a: warn o critical
SWAP_THRESHOLD_MB=1024    # Reiniciar si swap usado supera este valor en MB
CPU_THRESHOLD=90          # % de CPU load average — reiniciar si se supera
WEEKLY_DAY="Sunday"       # Día de reinicio semanal (Monday..Sunday)
WEEKLY_HOUR=3             # Hora del reinicio semanal (3 = 03:00 AM)
MONITOR_INTERVAL=300      # Segundos entre cada chequeo (300 = 5 min)
RESTART_COOLDOWN=3600     # Segundos mínimos entre reinicios (1 hora)

# ── RUTAS ─────────────────────────────────────────────────────
# Seguridad: el monitor corre como root, así que el directorio y el script instalados
# pertenecen a root y NO son modificables por otros usuarios (evita escalada de privilegios).
# Solo el log, el estado y los triggers son escribibles por el grupo correspondiente.
INSTALL_DIR="/usr/local/savant-maintenance"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LOG_FILE="/usr/local/savant-maintenance/savant_maintenance.log"
STATE_FILE="/usr/local/savant-maintenance/maintenance_state"  # guarda timestamp del último reinicio
SCLI="/Users/Shared/Savant/Applications/RacePointMedia/sclibridge"
LOCK_FILE="/usr/local/savant-maintenance/maintenance.lock"
TRIGGER_SOFT="/usr/local/savant-maintenance/trigger_soft_reboot"   # Blueprint escribe aquí → monitor ejecuta soft reboot
TRIGGER_HARD="/usr/local/savant-maintenance/trigger_hard_restart"  # Blueprint escribe aquí → monitor ejecuta hard reboot

# ── DETECTAR SI CORRE COMO ROOT ───────────────────────────────
# Blueprint llama: sudo /usr/local/savant-maintenance/savant_maintenance.sh restart
# → script ya ES root → no necesita sudo interno.
# rpm sin sudo → necesita maybe_sudo para kill/shutdown.
is_root() { [ "$(id -u)" -eq 0 ]; }
maybe_sudo() { if is_root; then "$@"; else sudo "$@"; fi; }

# ── LOGGING ───────────────────────────────────────────────────
log() {
  local level="$1"; shift
  local msg="[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $*"
  echo "$msg"
  echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
}
log_info()  { log "INFO " "$@"; }
log_warn()  { log "WARN " "$@"; }
log_error() { log "ERROR" "$@"; }
log_ok()    { log "OK   " "$@"; }

# ── UTILIDADES ────────────────────────────────────────────────
# ── Memory Pressure (indicador real de macOS) ────────────────
# Devuelve: normal / warn / critical
get_memory_pressure() {
  # memory_pressure nativo de macOS — salida: "System memory pressure: normal/warn/critical"
  # Requiere ejecutarse como root para ver la presión real del sistema.
  # Si no hay permisos, usar vm_stat como aproximación.
  local out
  out=$(memory_pressure 2>/dev/null)
  if [ -n "$out" ]; then
    # Extraer la última palabra de la línea "System memory pressure: ..."
    echo "$out" | awk '/[Ss]ystem memory pressure/{print tolower($NF); found=1} END{if(!found) print "normal"}'
  else
    # Fallback: calcular presión desde vm_stat (sin necesidad de sudo)
    local page_size free_pages inactive spec wired active total_pages avail_pct
    page_size=$(pagesize 2>/dev/null || echo 4096)
    local vs; vs=$(vm_stat 2>/dev/null)
    free_pages=$(echo "$vs"    | awk '/Pages free/     {gsub(/\./,"",$3); print $3+0}')
    inactive=$(echo "$vs"      | awk '/Pages inactive/ {gsub(/\./,"",$3); print $3+0}')
    spec=$(echo "$vs"          | awk '/Pages speculative/{gsub(/\./,"",$3); print $3+0}')
    wired=$(echo "$vs"         | awk '/Pages wired/    {gsub(/\./,"",$4); print $4+0}')
    active=$(echo "$vs"        | awk '/Pages active/   {gsub(/\./,"",$3); print $3+0}')
    total_pages=$(( free_pages + inactive + spec + wired + active ))
    local avail=$(( free_pages + inactive + spec ))
    if [ "$total_pages" -gt 0 ]; then
      avail_pct=$(( avail * 100 / total_pages ))
      if   [ "$avail_pct" -lt 5  ]; then echo "critical"
      elif [ "$avail_pct" -lt 15 ]; then echo "warn"
      else                               echo "normal"
      fi
    else
      echo "normal"
    fi
  fi
}

# ── Swap usado en MB ──────────────────────────────────────────
get_swap_used_mb() {
  # macOS awk no soporta aritmética de índices inline ($i+1 ilegal)
  # Usar variable temporal para el índice
  sysctl -n vm.swapusage 2>/dev/null | awk '{
    for(i=1;i<=NF;i++) {
      if($i=="used") {
        n=i+1; v=$n; gsub(/M/,"",v); print int(v)+0; exit
      }
    }
  }'
}

# ── CPU load average (1 minuto) en % ─────────────────────────
# En macOS top -l1 da el idle% — CPU usado = 100 - idle
get_cpu_percent() {
  local idle
  idle=$(top -l 1 -n 0 2>/dev/null | grep -i "cpu usage" | awk '{
    for(i=1;i<=NF;i++) {
      if($i ~ /idle/) {
        n=i-1; v=$n; gsub(/%/,"",v); print int(v)+0; exit
      }
    }
  }')
  if [ -n "$idle" ] && [ "$idle" -ge 0 ] 2>/dev/null; then
    echo $(( 100 - idle ))
  else
    # Fallback: load average — si loadavg/ncpu > umbral
    local loadavg ncpu used
    loadavg=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}' | cut -d. -f1)
    ncpu=$(sysctl -n hw.ncpu 2>/dev/null || echo 1)
    used=$(( (loadavg * 100) / ncpu ))
    echo "$used"
  fi
}

# ── Info completa del sistema ─────────────────────────────────
get_system_info() {
  local page_size mem_total mem_total_gb
  page_size=$(pagesize 2>/dev/null || echo 4096)
  mem_total=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
  mem_total_gb=$(( mem_total / 1024 / 1024 / 1024 ))

  local vm_stat_out
  vm_stat_out=$(vm_stat 2>/dev/null)
  local mem_free   mem_inactive mem_wired mem_active
  mem_free=$(echo     "$vm_stat_out" | awk '/Pages free/     {gsub(/\./, "", $3); print $3+0}')
  mem_inactive=$(echo "$vm_stat_out" | awk '/Pages inactive/ {gsub(/\./, "", $3); print $3+0}')
  mem_wired=$(echo    "$vm_stat_out" | awk '/Pages wired/    {gsub(/\./, "", $4); print $4+0}')
  mem_active=$(echo   "$vm_stat_out" | awk '/Pages active/   {gsub(/\./, "", $3); print $3+0}')

  local free_mb=$(( mem_free * page_size / 1024 / 1024 ))
  local inactive_mb=$(( mem_inactive * page_size / 1024 / 1024 ))
  local wired_mb=$(( mem_wired * page_size / 1024 / 1024 ))
  local active_mb=$(( mem_active * page_size / 1024 / 1024 ))
  local swap_mb=$(get_swap_used_mb)
  local pressure=$(get_memory_pressure)
  local cpu=$(get_cpu_percent)

  echo "RAM: ${mem_total_gb}GB | Activa: ${active_mb}MB | Wired: ${wired_mb}MB | Libre: ${free_mb}MB | Cache(inactiva): ${inactive_mb}MB | Swap: ${swap_mb}MB | Pressure: ${pressure} | CPU: ${cpu}%"
}

get_last_restart() {
  [ -f "$STATE_FILE" ] && cat "$STATE_FILE" || echo "0"
}

set_last_restart() {
  date +%s > "$STATE_FILE"
}

seconds_since_last_restart() {
  local last now
  last=$(get_last_restart)
  now=$(date +%s)
  echo $(( now - last ))
}

is_weekly_restart_time() {
  local current_day current_hour
  current_day=$(date +%A)    # Monday, Tuesday, ...
  current_hour=$(date +%-H)  # 0-23 sin ceros

  if [ "$current_day" = "$WEEKLY_DAY" ] && [ "$current_hour" -eq "$WEEKLY_HOUR" ]; then
    return 0
  fi
  return 1
}

savant_process_count() {
  pgrep -f "RacePointMedia" 2>/dev/null | wc -l | tr -d ' '
}

# ── REINICIO ──────────────────────────────────────────────────
do_restart() {
  local reason="$1"
  local current_user; current_user=$(whoami)

  log_info "========================================================"
  log_info "HARD REBOOT — Motivo: ${reason:-manual} | Usuario: ${current_user}"
  log_info "Sistema: $(get_system_info)"
  log_info "========================================================"

  # Cooldown solo para monitor automático
  if [ "$reason" != "blueprint" ] && [ "$reason" != "monitor_trigger" ]; then
    local elapsed; elapsed=$(seconds_since_last_restart)
    if [ "$elapsed" -lt "$RESTART_COOLDOWN" ] && [ "$elapsed" -gt 0 ]; then
      local remaining=$(( RESTART_COOLDOWN - elapsed ))
      log_warn "Cooldown activo — último reinicio hace ${elapsed}s"
      log_warn "Para forzar elimina: $STATE_FILE"
      return 1
    fi
  fi
  set_last_restart

  # ── root (LaunchDaemon): shutdown directo ─────────────────
  if [ "$current_user" = "root" ]; then
    log_info "Ejecutando /sbin/shutdown -r now (root)"
    sleep 5
    /sbin/shutdown -r now "Hard Reboot por savant_maintenance" &
    return 0
  fi

  # ── rpm (consola): shutdown con sudo ──────────────────────
  if [ "$current_user" = "rpm" ]; then
    log_info "Ejecutando sudo /sbin/shutdown -r now"
    sleep 5
    sudo /sbin/shutdown -r now "Hard Reboot por savant_maintenance" &
    return 0
  fi

  # ── _savant (Blueprint): sin sudo → trigger file ──────────
  # El monitor (root) detecta el trigger y ejecuta shutdown
  log_info "Usuario _savant (Blueprint) — escribiendo trigger hard reboot"
  echo "$(date +%s):${reason}" > "$TRIGGER_HARD"
  if [ $? -eq 0 ]; then
    log_ok "Trigger escrito → monitor ejecutará shutdown en máx ${MONITOR_INTERVAL}s"
    return 0
  fi
  log_error "No se pudo escribir $TRIGGER_HARD"
  return 1
}

# ── SOFT REBOOT: reinicia solo el software RacePoint OS ──────
# Equivale al botón "Soft Reboot" en Savant System Monitor
do_soft_reboot() {
  local reason="${1:-manual}"
  local current_user; current_user=$(whoami)

  log_info "========================================================"
  log_info "SOFT REBOOT — Motivo: ${reason} | Usuario: ${current_user}"
  log_info "Sistema: $(get_system_info)"
  log_info "========================================================"

  local sm_pid
  sm_pid=$(pgrep -x "startupManager" 2>/dev/null | head -1)

  # ── _savant (Blueprint): dueño de startupManager, puede matar sin sudo ─
  if [ "$current_user" = "_savant" ]; then
    # sclibridge restartHost = "Invalid Command" — no existe, no intentar
    if [ -n "$sm_pid" ]; then
      log_info "kill -15 startupManager PID $sm_pid (sin sudo — _savant es dueño)"
      kill -15 "$sm_pid" 2>/dev/null
      sleep 3; kill -0 "$sm_pid" 2>/dev/null && kill -9 "$sm_pid" 2>/dev/null
      log_ok "startupManager terminado — launchd reiniciará Savant."
      return 0
    fi
    log_error "No se encontró startupManager."; return 1
  fi

  # ── root o rpm: kill startupManager con maybe_sudo ──────────
  # sclibridge restartHost = "Invalid Command" — confirmado en diagnóstico
  if [ -n "$sm_pid" ]; then
    log_info "sudo kill -15 startupManager (PID $sm_pid)"
    sudo kill -15 "$sm_pid" 2>/dev/null
    sleep 3; sudo kill -0 "$sm_pid" 2>/dev/null && sudo kill -9 "$sm_pid" 2>/dev/null
    sleep 2
    if sudo kill -0 "$sm_pid" 2>/dev/null; then
      log_error "startupManager sigue vivo. Intenta:"
      log_error "  sudo bash /usr/local/savant-maintenance/savant_maintenance.sh soft_reboot"
      return 1
    fi
    log_ok "startupManager terminado — launchd reiniciará Savant."
    return 0
  fi
  log_error "No se encontró startupManager."
  return 1
}

# ── MODO: soft_reboot (llamado desde blueprint) ───────────────
cmd_soft_reboot() {
  log_info "Soft Reboot solicitado — uid=$(id -u) user=$(id -un)"
  if ! is_root; then
    log_warn "Sin root. Desde Blueprint: sudo /usr/local/savant-maintenance/savant_maintenance.sh soft_reboot"
  fi
  do_soft_reboot "blueprint"
}

# ── MODO: restart — Hard reboot del host completo ─────────────
cmd_restart() {
  log_info "Hard Reboot solicitado — uid=$(id -u) user=$(id -un)"
  if ! is_root; then
    log_warn "Sin root. Desde Blueprint: sudo /usr/local/savant-maintenance/savant_maintenance.sh restart"
  fi
  do_restart "blueprint"
}

# ── MODO: status ──────────────────────────────────────────────
cmd_status() {
  local elapsed
  elapsed=$(seconds_since_last_restart)

  echo ""
  echo "══════════════════════════════════════════════════"
  echo "  SAVANT MAINTENANCE — Estado"
  echo "══════════════════════════════════════════════════"
  echo ""
  local pressure swap_mb cpu_pct
  pressure=$(get_memory_pressure)
  swap_mb=$(get_swap_used_mb)
  cpu_pct=$(get_cpu_percent)

  echo "  Sistema"
  echo "  ─────────────────────────────────────────────"
  echo "  $(get_system_info)"
  echo ""
  # Memory Pressure
  case "$pressure" in
    normal)   echo "  ✅  Memory Pressure: normal" ;;
    warn)     echo "  ⚠️  Memory Pressure: WARN  ← reinicio si PRESSURE_WARN=warn" ;;
    critical) echo "  ❌  Memory Pressure: CRITICAL ← reiniciará" ;;
    *)        echo "  ℹ️   Memory Pressure: ${pressure}" ;;
  esac
  # Swap
  if [ -n "$swap_mb" ] && [ "$swap_mb" -ge "$SWAP_THRESHOLD_MB" ] 2>/dev/null; then
    echo "  ⚠️  Swap: ${swap_mb}MB ← supera umbral de ${SWAP_THRESHOLD_MB}MB"
  else
    echo "  ✅  Swap: ${swap_mb}MB (umbral: ${SWAP_THRESHOLD_MB}MB)"
  fi
  # CPU
  if [ -n "$cpu_pct" ] && [ "$cpu_pct" -ge "$CPU_THRESHOLD" ] 2>/dev/null; then
    echo "  ⚠️  CPU: ${cpu_pct}% ← supera umbral de ${CPU_THRESHOLD}%"
  else
    echo "  ✅  CPU: ${cpu_pct}% (umbral: ${CPU_THRESHOLD}%)"
  fi
  echo ""
  echo "  Procesos Savant activos: $(savant_process_count)"
  echo ""
  echo "  Último reinicio"
  echo "  ─────────────────────────────────────────────"
  if [ "$elapsed" -gt 0 ]; then
    local elapsed_h=$(( elapsed / 3600 ))
    local elapsed_m=$(( (elapsed % 3600) / 60 ))
    echo "  Hace ${elapsed_h}h ${elapsed_m}m"
  else
    echo "  Sin registro de reinicios previos"
  fi
  echo ""
  echo "  Próximo reinicio programado"
  echo "  ─────────────────────────────────────────────"
  echo "  Semanal: ${WEEKLY_DAY} a las $(printf '%02d:00' $WEEKLY_HOUR)"
  echo "  Por pressure: si memory_pressure >= ${PRESSURE_WARN}"
  echo "  Por swap:     si swap usado >= ${SWAP_THRESHOLD_MB}MB  (actual: ${swap_mb}MB)"
  echo "  Por CPU:      si load avg >= ${CPU_THRESHOLD}%          (actual: ${cpu_pct}%)"
  echo "  Chequeo cada: $((MONITOR_INTERVAL/60)) minutos"
  echo ""
  # Estado del LaunchDaemon del monitor
  local monitor_plist="/Library/LaunchDaemons/com.savant.maintenance.plist"
  if [ -f "$monitor_plist" ]; then
    local svc_status
    svc_status=$(sudo launchctl list com.savant.maintenance 2>/dev/null | grep '"PID"' | awk '{print $3}' | tr -d ';')
    [ -n "$svc_status" ] && echo "  Monitor: ✅ ACTIVO (PID $svc_status)" || echo "  Monitor: ⚠️  instalado pero no activo"
  else
    echo "  Monitor: ❌ no instalado  (usa: $0 install)"
  fi
  echo ""
  echo "  Log: $LOG_FILE"
  echo "══════════════════════════════════════════════════"
  echo ""
}

# ── MODO: monitor (loop continuo) ─────────────────────────────
cmd_monitor() {
  # Evitar múltiples instancias
  if [ -f "$LOCK_FILE" ]; then
    local old_pid
    old_pid=$(cat "$LOCK_FILE" 2>/dev/null)
    if kill -0 "$old_pid" 2>/dev/null; then
      log_warn "Monitor ya corriendo (PID $old_pid). Saliendo."
      exit 0
    fi
  fi
  echo $$ > "$LOCK_FILE"
  trap "rm -f '$LOCK_FILE'; exit" INT TERM EXIT

  log_info "Monitor iniciado (PID $$) como usuario: $(whoami)"
  log_info "Config: pressure>=${PRESSURE_WARN} | swap>=${SWAP_THRESHOLD_MB}MB | cpu>=${CPU_THRESHOLD}% | semanal=${WEEKLY_DAY} ${WEEKLY_HOUR}:00 | intervalo=${MONITOR_INTERVAL}s"

  local weekly_fired=false

  # Limpiar/crear trigger files al arrancar
  : > "$TRIGGER_SOFT" 2>/dev/null; : > "$TRIGGER_HARD" 2>/dev/null

  while true; do
      local current_day current_hour
    current_day=$(date +%A)
    current_hour=$(date +%-H)

    # ── Trigger files de Blueprint ───────────────────────────
    if [ -s "$TRIGGER_HARD" ]; then
      local tc; tc=$(cat "$TRIGGER_HARD" 2>/dev/null)
      : > "$TRIGGER_HARD"
      log_info "Trigger Hard Reboot recibido desde Blueprint: $tc"
      do_restart "monitor_trigger"
    fi
    if [ -s "$TRIGGER_SOFT" ]; then
      local ts; ts=$(cat "$TRIGGER_SOFT" 2>/dev/null)
      : > "$TRIGGER_SOFT"
      log_info "Trigger Soft Reboot recibido desde Blueprint: $ts"
      do_soft_reboot "monitor_trigger"
    fi

    # ── Recopilar métricas ───────────────────────────────────
    local pressure swap_mb cpu_pct
    pressure=$(get_memory_pressure)
    swap_mb=$(get_swap_used_mb)
    cpu_pct=$(get_cpu_percent)

    local triggered=false
    local trigger_reason=""

    # ── Chequeo de Memory Pressure ───────────────────────────
    if [ "$pressure" = "critical" ]; then
      trigger_reason="memory_pressure_critical"
      triggered=true
    elif [ "$pressure" = "warn" ] && [ "$PRESSURE_WARN" = "warn" ]; then
      trigger_reason="memory_pressure_warn"
      triggered=true
    fi

    # ── Chequeo de Swap ──────────────────────────────────────
    if [ "$triggered" = "false" ] && [ -n "$swap_mb" ] && [ "$swap_mb" -ge "$SWAP_THRESHOLD_MB" ] 2>/dev/null; then
      trigger_reason="swap_alto_${swap_mb}MB"
      triggered=true
    fi

    # ── Chequeo de CPU ───────────────────────────────────────
    if [ "$triggered" = "false" ] && [ -n "$cpu_pct" ] && [ "$cpu_pct" -ge "$CPU_THRESHOLD" ] 2>/dev/null; then
      trigger_reason="cpu_alto_${cpu_pct}pct"
      triggered=true
    fi

    if [ "$triggered" = "true" ]; then
      log_warn "ALERTA — Motivo: ${trigger_reason}"
      log_warn "$(get_system_info)"
      # Pressure y swap → soft reboot (solo reinicia software Savant, menos invasivo)
      # CPU alto        → hard reboot (puede indicar proceso colgado a nivel OS)
      if [[ "$trigger_reason" == cpu_* ]]; then
        do_restart "$trigger_reason"
      else
        do_soft_reboot "$trigger_reason"
      fi

    # ── Reinicio semanal ────────────────────────────────────
    elif is_weekly_restart_time; then
      if [ "$weekly_fired" = "false" ]; then
        log_info "Reinicio semanal programado (${WEEKLY_DAY} ${WEEKLY_HOUR}:00)"
        do_restart "reinicio_semanal"
        weekly_fired=true
      fi
    else
      weekly_fired=false
      log_info "Chequeo OK — Pressure: ${pressure} | Swap: ${swap_mb}MB | CPU: ${cpu_pct}% | ${current_day} ${current_hour}:xx"
    fi

    sleep "$MONITOR_INTERVAL"
  done
}

# ── MODO: install (LaunchDaemon para el monitor) ───────────────
cmd_install() {
  local install_dir="$INSTALL_DIR"
  local install_path="${install_dir}/savant_maintenance.sh"
  local plist="/Library/LaunchDaemons/com.savant.maintenance.plist"

  echo ""
  log_info "========================================================"
  log_info "INSTALANDO SAVANT MAINTENANCE"
  log_info "========================================================"

  # ── Crear /usr/local/savant-maintenance/ si no existe ─────────────────────
  if [ ! -d "$install_dir" ]; then
    log_info "Directorio ${install_dir} no existe — creando..."
    if sudo mkdir -p "$install_dir"; then
      log_ok "Directorio ${install_dir} creado."
    else
      log_error "No se pudo crear ${install_dir}."
      return 1
    fi
  else
    log_ok "Directorio ${install_dir} ya existe."
  fi

  # Directorio propiedad de root y NO escribible por otros: el monitor corre como root y
  # ejecuta el script desde aquí. Con permisos 777 cualquier usuario podría reemplazar el
  # script y obtener root (escalada de privilegios).
  sudo chown root:wheel "$install_dir"
  sudo chmod 755 "$install_dir"

  # Archivos de datos: escribibles solo por el grupo admin (usuario rpm) y, en el caso de
  # los triggers, por el grupo del usuario _savant que usa Blueprint.
  local grupo_savant="admin"
  dscl . -read /Groups/_savant >/dev/null 2>&1 && grupo_savant="_savant"
  for f in "$LOG_FILE" "$STATE_FILE" "$LOCK_FILE"; do
    sudo touch "$f" && sudo chown root:admin "$f" && sudo chmod 664 "$f"
  done
  for f in "$TRIGGER_SOFT" "$TRIGGER_HARD"; do
    sudo touch "$f" && sudo chown "root:${grupo_savant}" "$f" && sudo chmod 664 "$f"
  done
  log_ok "Permisos configurados: script solo-root; log/estado para admin; triggers para ${grupo_savant}."

  # ── Copiar script a ubicación permanente ─────────────────────
  log_info "Copiando script a ${install_path}..."
  if sudo cp "$0" "$install_path" && sudo chown root:wheel "$install_path" && sudo chmod 755 "$install_path"; then
    log_ok "Script instalado en ${install_path}."
  else
    log_error "Error copiando script. Verifica permisos sudo."
    return 1
  fi

  # ── Crear el plist del LaunchDaemon ──────────────────────────
  log_info "Creando LaunchDaemon plist en ${plist}..."
  sudo tee "$plist" > /dev/null << PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.savant.maintenance</string>

  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${install_path}</string>
    <string>monitor</string>
  </array>

  <!-- Arrancar al boot del sistema sin necesitar login -->
  <key>RunAtLoad</key>
  <true/>

  <!-- Reiniciar el monitor si muere inesperadamente -->
  <key>KeepAlive</key>
  <true/>

  <!-- Esperar 30s antes de reiniciar para evitar loops -->
  <key>ThrottleInterval</key>
  <integer>30</integer>

  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
    <key>HOME</key>
    <string>/var/root</string>
  </dict>

  <key>StandardOutPath</key>
  <string>/usr/local/savant-maintenance/savant_maintenance.log</string>
  <key>StandardErrorPath</key>
  <string>/usr/local/savant-maintenance/savant_maintenance.log</string>

  <key>WorkingDirectory</key>
  <string>${install_dir}</string>
</dict>
</plist>
PLIST_EOF

  sudo chown root:wheel "$plist"
  sudo chmod 644 "$plist"

  # ── Cargar el daemon (activo ahora y en cada boot) ────────────
  # Descargar si había una versión anterior
  sudo launchctl unload "$plist" 2>/dev/null

  # load -w escribe Disabled=false en la DB de launchd →
  # el daemon sobrevive reinicios aunque el plist no tenga Disabled key
  if sudo launchctl load -w "$plist"; then
    log_ok "LaunchDaemon cargado en launchctl."
  else
    # macOS 13+ Ventura — usar bootstrap
    if sudo launchctl bootstrap system "$plist" 2>/dev/null; then
      log_ok "LaunchDaemon registrado (bootstrap system)."
    else
      log_warn "launchctl no confirmó la carga — activo en próximo boot."
    fi
  fi

  # ── Verificar que arrancó ─────────────────────────────────────
  sleep 2
  local pid
  pid=$(sudo launchctl list com.savant.maintenance 2>/dev/null | grep '"PID"' | awk '{print $3}' | tr -d '";')
  echo ""
  if [ -n "$pid" ] && [ "$pid" != "0" ]; then
    log_ok "Monitor activo — PID ${pid}"
  else
    log_warn "PID no visible aún — puede tardar unos segundos en arrancar."
    log_info "Verifica con: sudo launchctl list com.savant.maintenance"
  fi

  echo ""
  log_ok "Instalación completa."
  log_info "  Directorio: ${install_dir}"
  log_info "  Script:     ${install_path}"
  log_info "  Plist:      ${plist}"
  log_info "  Log:        ${LOG_FILE}"
  echo ""
  log_info "  Desde Savant Blueprint — Run Shell Script:"
  log_info "    #!/bin/bash"
  log_info "    sudo /usr/local/savant-maintenance/savant_maintenance.sh soft_reboot"
  log_info "    --- o para hard reboot ---"
  log_info "    sudo /usr/local/savant-maintenance/savant_maintenance.sh restart"
  log_info "  CRITICO: usar 'sudo' — sin el el script no tiene permisos root"
  log_info "  Estado:     ${install_path} status"
  log_info "  Desactivar: ${install_path} uninstall"
  echo ""
}

# ── MODO: uninstall ────────────────────────────────────────────
cmd_uninstall() {
  local plist="/Library/LaunchDaemons/com.savant.maintenance.plist"
  sudo launchctl unload "$plist" 2>/dev/null
  sudo rm -f "$plist"
  rm -f "$LOCK_FILE"
  log_ok "Servicio de mantenimiento desinstalado."
}

# ── MODO: logs ─────────────────────────────────────────────────
cmd_logs() {
  local lines="${2:-30}"
  echo ""
  echo "═══ Últimas $lines líneas de $LOG_FILE ═══"
  tail -n "$lines" "$LOG_FILE" 2>/dev/null || echo "(log vacío o no existe)"
  echo ""
}

# ── MAIN ──────────────────────────────────────────────────────
case "${1:-status}" in
  soft_reboot) cmd_soft_reboot ;;
  restart)     cmd_restart     ;;
  monitor)     cmd_monitor     ;;
  status)      cmd_status      ;;
  install)     cmd_install     ;;
  uninstall)   cmd_uninstall   ;;
  logs)        cmd_logs "$@"   ;;
  *)
    echo ""
    echo "Uso: $0 {soft_reboot|restart|monitor|status|install|uninstall|logs}"
    echo ""
    echo "  soft_reboot — Reinicia solo el software RacePoint OS (Soft Reboot)"
    echo "  restart     — Hard reboot del host completo"
    echo "  monitor     — Inicia el monitor de pressure/swap/cpu + reinicio semanal"
    echo "  status      — Muestra estado del sistema y umbrales"
    echo "  install     — Instala el monitor como servicio del sistema"
    echo "  uninstall   — Elimina el servicio"
    echo "  logs [n]    — Muestra las últimas n líneas del log (default: 30)"
    echo ""
    exit 1
    ;;
esac