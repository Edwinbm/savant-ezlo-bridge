#!/usr/bin/env ruby
# =============================================================
# ezlo_tool.rb: instalación, control interactivo y diagnóstico de la integración Ezlo ⇄ Savant
#
# Coloca este archivo junto a: ezlo_hub.xml (perfil del driver), rubi_direct.sh y rubi_server.rb
#
# Seguridad:
#   - La configuración y el token se guardan en ~/.ezlo/ con permisos 0600 (nunca en /tmp).
#   - Las claves de autenticación de Ezlo (SALT y AppKey) NO están en este código: se leen
#     del perfil ezlo_hub.xml o de las variables EZLO_MMS_SALT y EZLO_APP_KEY.
#   - Ningún dato del usuario pasa por la shell: curl se invoca con lista de argumentos.
# =============================================================

require 'socket'
require 'json'
require 'net/http'
require 'digest/sha1'
require 'digest/md5'
require 'uri'
require 'base64'
require 'securerandom'
require 'fileutils'
require 'io/console'
require 'etc'

# ─────────────────────────────────────────────────────────────
# RUTAS RELATIVAS AL DIRECTORIO DE ESTE SCRIPT
# ─────────────────────────────────────────────────────────────
TOOL_DIR    = File.expand_path(File.dirname(__FILE__))
PROFILE_SRC = File.join(TOOL_DIR, 'ezlo_hub.xml')
BRIDGE_SH   = File.join(TOOL_DIR, 'rubi_direct.sh')
DATA_DIR    = File.join(Dir.home, '.ezlo')
CONFIG_FILE = File.join(DATA_DIR, 'config.json')
TOKEN_CACHE = File.join(DATA_DIR, 'token_cache.json')

# Directorio de instalación del bridge — fuera de ~/Downloads para evitar
# bloqueo TCC de macOS cuando el LaunchDaemon arranca sin sesión de usuario.
# /usr/local/ no tiene restricciones de privacidad (TCC).
INSTALL_DIR      = '/usr/local/ezlo'
BRIDGE_INSTALLED = File.join(INSTALL_DIR, 'rubi_direct.sh')

# Detectar el directorio componentProfiles del Savant host automáticamente.
# Orden de búsqueda:
#   1. Carpeta hermana al script (cuando el .rpmConfig está junto a ezlo_tool.rb)
#   2. Rutas estándar del Pro Host en /Users/*/
PROFILES_DIR = Dir.glob(File.join(TOOL_DIR, '*.rpmConfig', 'componentProfiles')).first ||
               Dir.glob(File.join(File.dirname(TOOL_DIR), '*.rpmConfig', 'componentProfiles')).first ||
               Dir.glob('/Users/*/*.rpmConfig/componentProfiles').first ||
               Dir.glob('/Users/*/* copy.rpmConfig/componentProfiles').first ||
               Dir.glob('/Users/*/*.rpmConfig copy/componentProfiles').first
PROFILE_DST  = PROFILES_DIR ? File.join(PROFILES_DIR, 'ezlo_hub.xml') : nil

AUTH_BASE = 'https://vera-us-oem-autha11.mios.com/autha/auth/username/'
TOKEN_URI = URI('https://cloud.ezlo.com/mca-router/token/exchange/legacy-to-cloud/')
SYNC_URI  = URI('https://api-cloud.ezlo.com/v1/request')

# Claves de la API de autenticación de Ezlo: se toman del perfil del driver o del entorno.
def auth_keys
  @auth_keys ||= begin
    xml = [PROFILE_SRC, PROFILE_DST].compact.find { |f| File.exist?(f) }
    text = xml ? File.read(xml) : ''
    salt = ENV['EZLO_MMS_SALT'] || text[/EZLO_MMS_SALT\s*=\s*'([^']+)'/, 1]
    key  = ENV['EZLO_APP_KEY']  || text[/AppKey=([0-9A-Fa-f]+)/, 1]
    unless salt && key
      raise 'Faltan EZLO_MMS_SALT / EZLO_APP_KEY: coloca ezlo_hub.xml junto al tool o define las variables'
    end
    { salt: salt, app_key: key }
  end
end

def ensure_data_dir
  FileUtils.mkdir_p(DATA_DIR)
  File.chmod(0o700, DATA_DIR)
end

def write_private(path, content)
  ensure_data_dir
  File.open(path, File::WRONLY | File::CREAT | File::TRUNC, 0o600) { |f| f.write(content) }
  File.chmod(0o600, path)
end

# ── COLORES ───────────────────────────────────────────────────
def c(msg, col)
  codes = { red:31, green:32, yellow:33, cyan:36, white:37, bold:1, magenta:35 }
  "\e[#{codes[col]}m#{msg}\e[0m"
end
def ok(m);   puts c("  ✅  #{m}", :green);  end
def fail(m); puts c("  ❌  #{m}", :red);    end
def info(m); puts c("  ℹ️   #{m}", :cyan);   end
def warn(m); puts c("  ⚠️   #{m}", :yellow); end
def head(m); puts c("\n#{m}", :bold);        end
def sep;     puts c("─" * 62, :white);       end

# ── PUERTOS ───────────────────────────────────────────────────
def port_open?(host, port, timeout = 3)
  Socket.tcp(host, port, connect_timeout: timeout) { true }
rescue
  false
end

# ═════════════════════════════════════════════════════════════
# PASO 0 — CONFIGURACIÓN INICIAL
# Pide credenciales la primera vez. Guarda en .ezlo_config.json
# ═════════════════════════════════════════════════════════════
def load_or_ask_config
  if File.exist?(CONFIG_FILE)
    cfg = JSON.parse(File.read(CONFIG_FILE))
    if %w[hub_ip hub_port username password serial_id].all? { |k| cfg[k].to_s.strip != '' }
      return cfg
    end
  end

  system('clear')
  puts c("=" * 62, :bold)
  puts c("  EZLO HUB — Configuración inicial", :bold)
  puts c("=" * 62, :bold)
  puts c("\n  Primera ejecución. Ingresa los datos de tu hub Ezlo.", :yellow)
  puts c("  Se guardarán en #{CONFIG_FILE}\n", :white)

  print c("  IP del hub Ezlo          (ej. 192.168.1.50): ", :cyan)
  hub_ip = $stdin.gets.to_s.strip
  abort c("  IP no válida", :red) unless hub_ip =~ /\A\d{1,3}(\.\d{1,3}){3}\z/

  print c("  Puerto del hub           [17000]: ", :cyan)
  hub_port = $stdin.gets.to_s.strip.to_i
  hub_port = 17000 if hub_port.zero?

  print c("  Usuario (no email)       : ", :cyan)
  username = $stdin.gets.to_s.strip

  print c("  Contraseña               : ", :cyan)
  password = ($stdin.tty? ? $stdin.noecho(&:gets) : $stdin.gets).to_s.strip
  puts ''

  print c("  Serial ID del hub        : ", :cyan)
  serial_id = $stdin.gets.to_s.strip

  cfg = {
    'hub_ip'    => hub_ip,
    'hub_port'  => hub_port,
    'username'  => username,
    'password'  => password,
    'serial_id' => serial_id
  }
  write_private(CONFIG_FILE, JSON.pretty_generate(cfg))
  puts c("\n  ✅  Configuración guardada.\n", :green)
  cfg
end

# ═════════════════════════════════════════════════════════════
# PASO 1 — PERFIL XML: verificar y copiar al directorio correcto
# ═════════════════════════════════════════════════════════════
def ensure_profile_installed
  head "PASO 1 — Perfil ezlo_hub.xml"
  sep

  unless File.exist?(PROFILE_SRC)
    fail "No se encontró ezlo_hub.xml en #{TOOL_DIR}"
    warn "Coloca ezlo_hub.xml en la misma carpeta que este script."
    return false
  end
  ok "Fuente: #{PROFILE_SRC}"

  if PROFILE_DST.nil?
    fail "No se detectó el directorio componentProfiles automáticamente."
    warn "Copia manualmente ezlo_hub.xml a:"
    warn "  /Users/<RPM>/<proyecto>.rpmConfig/componentProfiles/"
    return false
  end
  info "Destino: #{PROFILE_DST}"

  if File.exist?(PROFILE_DST)
    src_md5 = Digest::MD5.file(PROFILE_SRC).hexdigest rescue nil
    dst_md5 = Digest::MD5.file(PROFILE_DST).hexdigest rescue nil
    if src_md5 && src_md5 == dst_md5
      ok "Perfil ya instalado y actualizado — sin cambios."
      return true
    end
    warn "El perfil destino es diferente. Actualizando..."
  else
    info "Perfil no encontrado en destino. Instalando..."
  end

  begin
    FileUtils.cp(PROFILE_SRC, PROFILE_DST)
    ok "Perfil copiado a componentProfiles."
    info "Reinicia el driver en Savant para que cargue el nuevo XML."
    true
  rescue => e
    fail "Error al copiar: #{e.message}"
    false
  end
end

# ═════════════════════════════════════════════════════════════
# PASO 2 — BRIDGE: permisos de ejecución + arranque automático
# ═════════════════════════════════════════════════════════════
def ensure_bridge_running
  head "PASO 2 — Bridge rubi_direct.sh"
  sep

  unless File.exist?(BRIDGE_SH)
    fail "No se encontró rubi_direct.sh en #{TOOL_DIR}"
    warn "Coloca rubi_direct.sh en la misma carpeta que este script."
    return false
  end

  # Asegurar permisos de ejecución
  unless File.executable?(BRIDGE_SH)
    info "Asignando permisos de ejecución..."
    begin
      File.chmod(0755, BRIDGE_SH)
      ok "chmod +x rubi_direct.sh — listo."
    rescue => e
      warn "No se pudo asignar permisos: #{e.message}"
      warn "Ejecuta manualmente: chmod +x #{BRIDGE_SH}"
    end
  else
    ok "rubi_direct.sh ya tiene permisos de ejecución."
  end

  # ¿Ya está corriendo?
  if port_open?('127.0.0.1', 25809)
    pids = `lsof -ti :25809 2>/dev/null`.strip
    ok "Puerto 25809 activo — bridge ya corriendo (PID #{pids.empty? ? '?' : pids})."
    return true
  end

  # Iniciar en background
  info "Puerto 25809 inactivo. Iniciando bridge en background..."
  log_file = '/tmp/rubi_direct.log'
  pid = spawn(BRIDGE_SH.to_s, out: [log_file, 'a'], err: [log_file, 'a'])
  Process.detach(pid)

  print "  Esperando"
  8.times do
    sleep 1
    print "."
    if port_open?('127.0.0.1', 25809)
      puts ""
      ok "Bridge iniciado correctamente (PID #{pid})."
      return true
    end
  end
  puts ""
  fail "El bridge no levantó en 8 segundos."
  warn "Revisa: tail -20 #{log_file}"
  false
end

# ═════════════════════════════════════════════════════════════
# ═════════════════════════════════════════════════════════════
# PASO 2B — LAUNCHDAEMON: arranque automático al boot del sistema
# LaunchDaemon (no LaunchAgent) porque:
#   LaunchAgent → solo arranca con sesión GUI del usuario ❌
#   LaunchDaemon → arranca al boot, sin importar si hay login ✅
# Requiere sudo para escribir en /Library/LaunchDaemons/
# ═════════════════════════════════════════════════════════════
LAUNCH_LABEL = 'com.ezlo.rubi-bridge'
LAUNCH_PLIST = "/Library/LaunchDaemons/#{LAUNCH_LABEL}.plist"

# ═════════════════════════════════════════════════════════════
# PASO 2C — INSTALAR SCRIPTS EN /usr/local/ezlo/
# Los LaunchDaemons en macOS no pueden acceder a ~/Downloads
# debido a TCC (privacidad). Copiamos los scripts a /usr/local/ezlo/
# que es un directorio del sistema sin restricciones de acceso.
# ═════════════════════════════════════════════════════════════
def ensure_scripts_installed
  head "PASO 2C — Instalando scripts en #{INSTALL_DIR}"
  sep

  # Archivos a instalar: el bridge sh y el server rb
  bridge_rb_src = File.join(TOOL_DIR, 'rubi_server.rb')
  bridge_rb_dst = File.join(INSTALL_DIR, 'rubi_server.rb')

  # Verificar que los archivos fuente existen
  missing = []
  missing << BRIDGE_SH    unless File.exist?(BRIDGE_SH)
  missing << bridge_rb_src unless File.exist?(bridge_rb_src)
  unless missing.empty?
    missing.each { |f| fail "No se encontró: #{f}" }
    warn "Coloca todos los archivos en la misma carpeta que este script."
    return false
  end

  # Crear directorio de instalación con sudo
  unless File.directory?(INSTALL_DIR)
    info "Creando #{INSTALL_DIR}..."
    system('sudo', 'mkdir', '-p', INSTALL_DIR)
    system('sudo', 'chown', "#{Etc.getlogin || ENV['USER']}:staff", INSTALL_DIR)
  end

  # Copiar archivos — comparar MD5 para no copiar si son iguales
  files_to_copy = {
    BRIDGE_SH    => BRIDGE_INSTALLED,
    bridge_rb_src => bridge_rb_dst
  }

  all_ok = true
  files_to_copy.each do |src, dst|
    src_md5 = Digest::MD5.file(src).hexdigest rescue nil
    dst_md5 = File.exist?(dst) ? (Digest::MD5.file(dst).hexdigest rescue nil) : nil

    if src_md5 && src_md5 == dst_md5
      ok "#{File.basename(dst)} — ya instalado y actualizado."
    else
      action = File.exist?(dst) ? "Actualizando" : "Instalando"
      info "#{action} #{File.basename(dst)}..."
      if system('sudo', 'cp', src, dst) && system('sudo', 'chmod', '755', dst)
        ok "#{File.basename(dst)} instalado en #{INSTALL_DIR}"
      else
        fail "Error copiando #{File.basename(src)}"
        all_ok = false
      end
    end
  end

  # Actualizar rubi_direct.sh instalado para que apunte al rb correcto
  # (el sh original puede tener rutas relativas a Downloads)
  if File.exist?(BRIDGE_INSTALLED)
    sh_content = File.read(BRIDGE_INSTALLED)
    # Reemplazar referencias a rubi_server.rb con path absoluto instalado
    if sh_content.include?('rubi_server.rb') && !sh_content.include?(INSTALL_DIR)
      new_content = sh_content.gsub(
        /ruby\s+['"']?.*rubi_server\.rb['"']?/,
        "ruby #{bridge_rb_dst}"
      ).gsub(
        /ruby\s+rubi_server\.rb/,
        "ruby #{bridge_rb_dst}"
      )
      if new_content != sh_content
        IO.popen("sudo tee '#{BRIDGE_INSTALLED}' > /dev/null", 'w') { |f| f.write(new_content) }
        system("sudo chmod +x '#{BRIDGE_INSTALLED}'")
        ok "rubi_direct.sh actualizado con path absoluto de rubi_server.rb"
      end
    end
  end

  all_ok
end

def ensure_launchagent_installed
  head "PASO 2B — LaunchDaemon (arranque automático al boot)"
  sep

  unless File.exist?(BRIDGE_SH)
    warn "rubi_direct.sh no encontrado — saltando LaunchDaemon."
    return false
  end

  current_user = `whoami`.strip

  # Detectar paths del sistema en tiempo de ejecucion
  ruby_path = (`which ruby 2>/dev/null`.strip.empty? ? '/usr/bin/ruby' : `which ruby`.strip)
  home_dir  = File.expand_path("~#{current_user}")
  log_path  = "/Users/#{current_user}/Library/Logs/rubi_bridge.log"

  plist_content = <<~PLIST
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
      "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
      <key>Label</key>
      <string>#{LAUNCH_LABEL}</string>

      <key>ProgramArguments</key>
      <array>
        <!-- ruby en foreground: launchd gestiona el ciclo de vida -->
        <!-- rubi_direct.sh sale con exit:0 y launchd no lo reinicia -->
        <string>#{ruby_path}</string>
        <string>#{INSTALL_DIR}/rubi_server.rb</string>
      </array>

      <!-- Correr como el usuario actual, no como root -->
      <key>UserName</key>
      <string>#{current_user}</string>

      <!-- Variables de entorno explícitas — CRÍTICO para boot sin login -->
      <!-- Sin esto el daemon arranca con PATH=/usr/bin:/bin y no encuentra ruby -->
      <key>EnvironmentVariables</key>
      <dict>
        <key>PATH</key>
        <string>/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>HOME</key>
        <string>#{home_dir}</string>
        <key>USER</key>
        <string>#{current_user}</string>
        <key>SHELL</key>
        <string>/bin/bash</string>
        <key>RUBY</key>
        <string>#{ruby_path}</string>
      </dict>

      <!-- Arrancar al boot del sistema, sin necesitar login -->
      <key>RunAtLoad</key>
      <true/>

      <!-- Reiniciar si muere por error, no si lo matamos manualmente -->
      <key>KeepAlive</key>
      <dict>
        <key>SuccessfulExit</key>
        <false/>
      </dict>

      <!-- Esperar 10s antes de reiniciar para evitar crash-loops -->
      <key>ThrottleInterval</key>
      <integer>10</integer>

      <!-- Log en directorio del usuario (siempre escribible en boot) -->
      <key>StandardOutPath</key>
      <string>#{log_path}</string>
      <key>StandardErrorPath</key>
      <string>#{log_path}</string>

      <key>WorkingDirectory</key>
      <string>#{INSTALL_DIR}</string>
    </dict>
    </plist>
  PLIST

  # ── ¿Ya está instalado y actualizado? ────────────────────────
  if File.exist?(LAUNCH_PLIST)
    existing = File.read(LAUNCH_PLIST) rescue ''
    if existing.include?('rubi_server.rb') && existing.include?(current_user) && existing.include?('EnvironmentVariables')
      status = `sudo launchctl list #{LAUNCH_LABEL} 2>/dev/null`.strip
      if status.include?('"Label"')
        pid_m = status.match(/"PID"\s*=\s*(\d+)/)
        pid_str = pid_m ? " (PID #{pid_m[1]})" : ''
        ok "LaunchDaemon ya activo#{pid_str}."
        return true
      else
        info "Plist existe pero no está cargado — recargando..."
        system("sudo launchctl unload  '#{LAUNCH_PLIST}' 2>/dev/null")
        system("sudo launchctl load -w '#{LAUNCH_PLIST}' 2>/dev/null")
        ok "LaunchDaemon recargado."
        return true
      end
    end
    warn "Plist desactualizado — actualizando..."
    system("sudo launchctl unload '#{LAUNCH_PLIST}' 2>/dev/null")
  end

  # ── Escribir plist (requiere sudo) ────────────────────────────
  info "Instalando LaunchDaemon en #{LAUNCH_PLIST}..."
  info "(Puede pedir contraseña de administrador)"
  puts ""

  IO.popen("sudo tee '#{LAUNCH_PLIST}' > /dev/null", 'w') { |f| f.write(plist_content) }

  unless File.exist?(LAUNCH_PLIST)
    fail "No se pudo crear #{LAUNCH_PLIST}"
    warn "Intenta ejecutar el tool con sudo: sudo ruby #{__FILE__}"
    return false
  end

  # Permisos correctos requeridos por launchd: root:wheel 644
  system("sudo chown root:wheel '#{LAUNCH_PLIST}'")
  system("sudo chmod 644 '#{LAUNCH_PLIST}'")

  # ── Cargar ahora (sin esperar reinicio) ───────────────────────
  loaded = system("sudo launchctl load -w '#{LAUNCH_PLIST}' 2>/dev/null")
  unless loaded
    system("sudo launchctl bootstrap system '#{LAUNCH_PLIST}' 2>/dev/null")
  end

  puts ""
  ok "LaunchDaemon instalado: #{LAUNCH_PLIST}"
  ok "rubi_direct.sh arrancará automáticamente al boot del sistema."
  info "Usuario: #{current_user}  |  WorkingDir: #{TOOL_DIR}"
  puts ""
  info "Para desactivarlo:  sudo launchctl unload '#{LAUNCH_PLIST}'"
  info "Para verificarlo:   sudo launchctl list #{LAUNCH_LABEL}"
  info "Log del daemon:     tail -f ~/Library/Logs/rubi_bridge.log"
  true
end


# ── HTTP ──────────────────────────────────────────────────────
# El hub usa un certificado autofirmado en la red local, por eso -k (solo hacia el hub).
def hub_get(path, token)
  args = ['curl', '-s', '-k', "https://#{$cfg['hub_ip']}:#{$cfg['hub_port']}#{path}",
          '-H', "Authorization: Basic #{token}", '--connect-timeout', '5', '--max-time', '10']
  IO.popen(args, &:read).to_s.gsub(/\n+/, '')
end

# ── TOKEN ─────────────────────────────────────────────────────
def load_cached_token
  return nil unless File.exist?(TOKEN_CACHE)
  data = JSON.parse(File.read(TOKEN_CACHE))
  Time.now.to_i - data['timestamp'].to_i < 82800 ? data['token'] : nil
rescue; nil
end

def save_token(token)
  write_private(TOKEN_CACHE, JSON.generate({ token: token, timestamp: Time.now.to_i }))
rescue StandardError
  nil
end

def get_fresh_token
  user      = $cfg['username']
  password  = $cfg['password']
  serial_id = $cfg['serial_id']

  info "Autenticando con MMS..."
  keys       = auth_keys
  hash_lower = Digest::SHA1.hexdigest("#{user.downcase}#{password}#{keys[:salt]}")
  hash_cs    = Digest::SHA1.hexdigest("#{user}#{password}#{keys[:salt]}")
  uri = URI(AUTH_BASE + URI.encode_www_form_component(user))
  uri.query = URI.encode_www_form('SHA1Password' => hash_lower, 'SHA1PasswordCS' => hash_cs,
                                  'PK_Oem' => 1, 'TokenVersion' => 2, 'AppKey' => keys[:app_key])
  data = JSON.parse(Net::HTTP.get(uri))
  raise "Sin Identity en respuesta MMS" unless data['Identity']

  info "Obteniendo token Cloud..."
  res = Net::HTTP.start(TOKEN_URI.host, TOKEN_URI.port, use_ssl: true) do |http|
    req = Net::HTTP::Get.new(TOKEN_URI)
    req['MMSAuth']    = data['Identity']
    req['MMSAuthSig'] = data['IdentitySignature']
    http.request(req)
  end
  cloud_token = JSON.parse(res.body)['token']
  raise "Sin cloud token" unless cloud_token

  info "Sincronizando token WSS..."
  post_data = {
    'call'   => 'access_keys_sync', 'version' => '1',
    'params' => { 'version' => 53, 'entity' => 'controller', 'uuid' => SecureRandom.uuid }
  }.to_json
  headers = {
    'Authorization' => "Bearer #{cloud_token}",
    'Accept'        => 'application/json',
    'Content-Type'  => 'application/json;charset=UTF-8',
    'User-Agent'    => 'RB Vera Bridge 1.0'
  }
  res2 = Net::HTTP.post(SYNC_URI, post_data, headers)
  sync = JSON.parse(res2.body)

  ctrl_uuid = nil
  sync.dig('data', 'keys')&.values&.each do |v|
    ctrl_uuid = v.dig('meta', 'entity', 'uuid') if v.dig('meta', 'entity', 'id') == serial_id
  end
  raise "Serial #{serial_id} no encontrado en sync" unless ctrl_uuid

  ctrl = nil
  sync.dig('data', 'keys')&.values&.each do |v|
    ctrl = v if v.dig('meta', 'target', 'uuid') == ctrl_uuid && v.dig('data', 'string')
  end
  raise "Sin datos de controller para #{ctrl_uuid}" unless ctrl

  wss = Base64.encode64(
    "#{ctrl.dig('meta', 'entity', 'uuid')}:#{ctrl.dig('data', 'string')}"
  ).gsub(/[\r\n "]+/, '')
  save_token(wss)
  wss
end

def get_token(force = false)
  if !force && (t = load_cached_token)
    info "Token cacheado válido."
    return t
  end
  get_fresh_token
end

# ── DISPOSITIVOS ──────────────────────────────────────────────
def device_id_file
  File.join(Dir.home, "ezloDeviceIDs_#{$cfg['serial_id']}.txt")
end

def read_device_id_file
  return {} unless File.exist?(device_id_file)
  lines = File.read(device_id_file).split("\n")
               .map { |l| l.gsub(/\r/, '').strip }.reject(&:empty?)
  mapping = {}
  lines.each_slice(2) { |id, uuid| mapping[uuid] = id if uuid }
  mapping
rescue => e
  warn "Error leyendo deviceIDFile: #{e.message}"
  {}
end

def get_devices(token)
  raw = hub_get('/v1/method/hub/devices/list', token)
  JSON.parse(raw).dig('result', 'devices') || []
rescue => e
  raise "Error obteniendo devices: #{e.message}"
end

def get_items(token, device_id)
  raw = hub_get('/v1/method/hub/items/list?' + URI.encode_www_form('deviceId' => device_id), token)
  JSON.parse(raw).dig('result', 'items') || []
rescue; []
end

# ── COMANDOS ──────────────────────────────────────────────────
def send_lock_cmd(token, item_uuid, value)
  path = "/v1/method/hub/item/value/set?" + URI.encode_www_form('_id' => item_uuid, 'value' => value)
  info "Enviando: #{path}"
  raw  = hub_get(path, token)
  info "Respuesta: #{raw[0..120]}"
  begin
    resp = JSON.parse(raw)
    resp['error'] ? (fail "Hub error: #{resp['error']}"; false) : true
  rescue
    warn "Respuesta no-JSON: #{raw[0..80]}"
    false
  end
end

def get_lock_value(token, device_uuid)
  items = get_items(token, device_uuid)
  item  = items.find { |i| i['name'] == 'door_lock' }
  item ? (item['value'] || item['valueFormatted'] || '?') : 'no encontrado'
end

# ── BROADCAST ─────────────────────────────────────────────────
def start_broadcast(token, device_uuid, &on_change)
  Thread.new do
    cmd = ['curl', '-s', '-k', "https://#{$cfg['hub_ip']}:#{$cfg['hub_port']}/v1/broadcasts",
           '-H', "Authorization: Basic #{token}", '--http1.1', '-N']
    IO.popen(cmd, err: File::NULL) do |io|
      buf = ''
      io.each_char do |ch|
        buf += ch
        next unless buf.include?("\n")
        lines = buf.split("\n")
        buf   = lines.last.end_with?("\n") ? '' : lines.pop.to_s
        lines.each do |line|
          next unless line.start_with?('data:')
          begin
            msg = JSON.parse(line.sub(/^data:/, '').strip)
            if msg.dig('result', 'deviceId') == device_uuid &&
               msg.dig('result', 'name') == 'door_lock'
              val = msg.dig('result', 'value') || msg.dig('result', 'valueFormatted')
              on_change.call(val) if val
            end
          rescue; end
        end
      end
    end
  rescue; end
end

# ═════════════════════════════════════════════════════════════
# DIAGNÓSTICO SAVANT
# ═════════════════════════════════════════════════════════════
def run_savant_diagnostics(token, device_uuid, lock_item_uuid, savant_id)
  hub_ip   = $cfg['hub_ip']
  hub_port = $cfg['hub_port']

  head "=" * 62
  puts c("  DIAGNÓSTICO DE INTEGRACIÓN CON SAVANT", :bold)
  head "=" * 62

  # A. deviceIDFile ──────────────────────────────────────────
  head "A. Archivo de IDs (#{device_id_file})"
  sep
  if File.exist?(device_id_file)
    raw         = File.read(device_id_file)
    lines_raw   = raw.split("\n")
    lines_clean = lines_raw.map { |l| l.gsub(/\r/, '').strip }.reject(&:empty?)

    if lines_raw.any? { |l| l.include?("\r") }
      fail "Archivo tiene \\r (CR) — BUG CRÍTICO"
      warn "Solución: rm '#{device_id_file}' y reconectar en Savant."
    else
      ok "Sin \\r — líneas limpias."
    end
    puts ""
    lines_clean.each_slice(2) { |id, uuid| info "  ID #{id} → #{uuid}" }
    puts ""

    mapping = {}
    lines_clean.each_slice(2) { |id, uuid| mapping[uuid] = id if uuid }
    if mapping[device_uuid]
      ok "Device UUID → ID Savant = #{mapping[device_uuid]}"
      if mapping[device_uuid] == savant_id.to_s
        ok "Address #{savant_id} confirmado ✓"
      else
        fail "ID en archivo = #{mapping[device_uuid]}, configuraste #{savant_id}"
        warn "Corrige DoorLockAddress en Savant a: #{mapping[device_uuid]}"
      end
    else
      fail "Device UUID #{device_uuid} NO está en el archivo."
    end
  else
    fail "Archivo NO existe: #{device_id_file}"
    warn "El driver lo crea al primer init exitoso."
  end

  # B. Simulación poll_status ────────────────────────────────
  head "B. Simulación de traducción UUID→ID (poll_status)"
  sep
  begin
    items   = JSON.parse(hub_get("/v1/method/hub/items/list", token)).dig('result', 'items') || []
    info "Items totales en el hub: #{items.size}"
    mapping = read_device_id_file
    lock_item = nil
    items.each do |item|
      item['deviceId'] = mapping[item['deviceId']] || item['deviceId']
      lock_item = item if item['_id'] == lock_item_uuid
    end
    if lock_item
      ok "Item door_lock encontrado:"
      info "  _id:      #{lock_item['_id']}"
      info "  deviceId: #{lock_item['deviceId']}  (ID Savant)"
      info "  value:    #{lock_item['value']}"
      puts ""
      if lock_item['deviceId'] == savant_id.to_s
        ok "deviceId = #{savant_id} ✓  →  DeviceAttributeID_door_lock_#{savant_id} = #{lock_item['_id']}"
      else
        fail "deviceId = #{lock_item['deviceId']}, no #{savant_id}"
        warn "Cambia DoorLockAddress en Savant a: #{lock_item['deviceId']}"
      end
    else
      fail "Item _id=#{lock_item_uuid} no encontrado."
    end
  rescue => e
    fail "Error en simulación: #{e.message}"
  end

  # C. Prueba directa del comando ────────────────────────────
  head "C. Prueba directa del comando de cerradura"
  sep
  info "URL ABRIR:  https://#{hub_ip}:#{hub_port}/v1/method/hub/item/value/set?_id=#{lock_item_uuid}&value=unsecured"
  info "URL CERRAR: https://#{hub_ip}:#{hub_port}/v1/method/hub/item/value/set?_id=#{lock_item_uuid}&value=secured"
  puts ""
  print c("  ¿Probar ABRIR la cerradura ahora? [s/n]: ", :yellow)
  if $stdin.gets.to_s.strip.downcase == 's'
    ok_cmd = send_lock_cmd(token, lock_item_uuid, 'unsecured')
    if ok_cmd
      sleep 5
      ok "Estado actual: #{get_lock_value(token, device_uuid)}"
    end
  end

  # D. Perfil XML ────────────────────────────────────────────
  head "D. Perfil ezlo_hub.xml en componentProfiles"
  sep
  if PROFILE_DST && File.exist?(PROFILE_DST)
    ok "Instalado: #{PROFILE_DST}  (#{File.size(PROFILE_DST)} bytes)"
    if File.exist?(PROFILE_SRC)
      match = Digest::MD5.file(PROFILE_SRC).hexdigest == Digest::MD5.file(PROFILE_DST).hexdigest rescue false
      match ? ok("MD5 coincide — versión actualizada ✓") : warn("MD5 diferente — hay una versión antigua instalada.")
    end
  else
    fail "Perfil NO encontrado en componentProfiles."
  end

  # D2. LaunchDaemon ─────────────────────────────────────────
  head "D2. LaunchDaemon (arranque automático al boot)"
  sep
  if File.exist?(LAUNCH_PLIST)
    ok "Plist instalado: #{LAUNCH_PLIST}"
    status = `sudo launchctl list #{LAUNCH_LABEL} 2>/dev/null`.strip
    if status.include?('"Label"')
      pid_match = status.match(/"PID"\s*=\s*(\d+)/)
      last_exit = status.match(/"LastExitStatus"\s*=\s*(\d+)/)
      pid_str  = pid_match ? "PID #{pid_match[1]}" : "no corriendo ahora"
      exit_str = last_exit ? "  |  último exit: #{last_exit[1]}" : ""
      ok "Activo en launchctl — #{pid_str}#{exit_str}"
    else
      warn "Plist existe pero no está registrado en launchctl."
      warn "Ejecuta: sudo launchctl load '#{LAUNCH_PLIST}'"
    end
  else
    fail "LaunchDaemon NO instalado — rubi_direct.sh no arrancará tras reinicio."
    warn "Ejecuta el tool de nuevo para instalarlo (pedirá contraseña sudo)."
  end

  # E. Bridge y puertos ──────────────────────────────────────
  head "E. Bridge y puertos"
  sep
  p25809 = port_open?('127.0.0.1', 25809)
  p25768 = port_open?('127.0.0.1', 25768)
  hub_ok = port_open?(hub_ip, hub_port.to_i)

  if p25809
    pids = `lsof -ti :25809 2>/dev/null`.strip
    ok "25809 (script-bridge M2): ACTIVO — PID #{pids.empty? ? '?' : pids}"
  else
    fail "25809 (script-bridge M2): INACTIVO — ejecutar: #{BRIDGE_SH}"
  end
  if p25768
    pids2 = `lsof -ti :25768 2>/dev/null`.strip
    ok "25768 (bridge interno):   ACTIVO — PID #{pids2.empty? ? '?' : pids2}"
  else
    fail "25768 (bridge interno):   INACTIVO"
    warn "→ En Savant System Monitor: M2 → Connect"
  end
  hub_ok ? ok("Hub #{hub_ip}:#{hub_port}: ACCESIBLE") : fail("Hub #{hub_ip}:#{hub_port}: NO ACCESIBLE")

  log_file = '/tmp/rubi_direct.log'
  if File.exist?(log_file)
    puts ""
    info "Log del bridge (últimas 8 líneas):"
    File.readlines(log_file).last(8).each { |l| puts c("    #{l.chomp}", :white) }
  end
  puts ""
  if p25809 && p25768 && hub_ok
    ok "Todos los servicios activos ✓"
  elsif p25809 && hub_ok && !p25768
    warn "→ Savant System Monitor: M2 → Connect"
  elsif !p25809
    warn "→ Inicia el bridge: #{BRIDGE_SH}"
  end

  # F. Resumen configuración Savant ──────────────────────────
  head "F. Configuración correcta para Savant"
  sep
  correct_id = read_device_id_file[device_uuid] || '?'
  puts ""
  puts c("  ┌─────────────────────────────────────────────────┐", :bold)
  puts c("  │  CONFIGURACIÓN SAVANT — CERRADURA               │", :bold)
  puts c("  ├─────────────────────────────────────────────────┤", :bold)
  puts c("  │  DoorLockAddress:  #{correct_id.to_s.ljust(30)}│", :green)
  puts c("  │  Device UUID:      #{device_uuid[0..29].ljust(30)}│", :cyan)
  puts c("  │  Item UUID:        #{lock_item_uuid[0..29].ljust(30)}│", :cyan)
  puts c("  ├─────────────────────────────────────────────────┤", :bold)
  puts c("  │  Comando ABRIR:                                  │", :bold)
  puts c("  │  ...?_id=#{lock_item_uuid[0..18]}...&value=unsecured│", :white)
  puts c("  │  Comando CERRAR:                                 │", :bold)
  puts c("  │  ...?_id=#{lock_item_uuid[0..18]}...&value=secured  │", :white)
  puts c("  └─────────────────────────────────────────────────┘", :bold)
  puts ""
end

# ═════════════════════════════════════════════════════════════
# MAIN
# ═════════════════════════════════════════════════════════════
system('clear')
puts c("=" * 62, :bold)
puts c("  EZLO HUB — Control + Diagnóstico Savant", :bold)
puts c("=" * 62, :bold)
puts ""

# ── Configuración ─────────────────────────────────────────────
$cfg = load_or_ask_config

if File.exist?(CONFIG_FILE)
  puts c("  Hub: #{$cfg['hub_ip']}  │  Usuario: #{$cfg['username']}  │  Serial: #{$cfg['serial_id']}", :white)
  print c("  ¿Usar esta configuración? [Enter=Sí / n=Editar]: ", :yellow)
  if $stdin.gets.to_s.strip.downcase == 'n'
    File.delete(CONFIG_FILE)
    $cfg = load_or_ask_config
  end
  puts ""
end

# ── Paso 1: Perfil XML ────────────────────────────────────────
ensure_profile_installed

# ── Paso 2: Bridge ────────────────────────────────────────────
ensure_bridge_running

# ── Paso 2C: Instalar scripts en /usr/local/ezlo/ (sin TCC) ──
ensure_scripts_installed

# ── Paso 2B: LaunchDaemon (arranque automático al boot) ───────
ensure_launchagent_installed

# ── Paso 3: Token ─────────────────────────────────────────────
head "PASO 3 — Autenticación"
sep
token = get_token rescue get_token(true)
ok "Token listo."
puts ""

# ── Paso 4: Cerradura ─────────────────────────────────────────
head "PASO 4 — Buscando cerradura..."
sep
devices = get_devices(token)
locks   = devices.select { |d|
  d['category'].to_s.downcase.include?('door_lock') ||
  d['category'].to_s.downcase.include?('lock')
}
if locks.empty?
  fail "No se encontraron cerraduras en el hub."
  exit 1
end

lock = if locks.size == 1
  locks.first
else
  locks.each_with_index { |l, i| info "[#{i+1}] #{l['name']} — #{l['_id']}" }
  print c("  Selecciona [1-#{locks.size}]: ", :yellow)
  locks[$stdin.gets.to_i - 1] || locks.first
end

device_uuid    = lock['_id']
lock_name      = lock['name']
ok "#{lock_name} → #{device_uuid}"

items     = get_items(token, device_uuid)
lock_item = items.find { |i| i['name'] == 'door_lock' }
if lock_item.nil?
  fail "No se encontró item 'door_lock'."
  exit 1
end
lock_item_uuid = lock_item['_id']
ok "Item door_lock → #{lock_item_uuid}"

mapping   = read_device_id_file
savant_id = mapping[device_uuid] || '?'
puts ""
puts c("  ┌──────────────────────────────────────────┐", :bold)
puts c("  │  ★  DoorLockAddress en Savant: #{savant_id.to_s.ljust(7)} ★  │", :green)
puts c("  └──────────────────────────────────────────┘", :bold)
puts ""

current_status = lock_item['value'] || '?'

# ── Menú principal ────────────────────────────────────────────
puts c("  [1] Control interactivo  (O=Abrir / C=Cerrar / S=Estado / R=Token / Q=Salir)", :white)
puts c("  [2] Diagnóstico completo Savant", :white)
puts c("  [3] Ambos", :white)
print c("  Selecciona: ", :yellow)
mode = $stdin.gets.to_s.strip

if %w[2 3].include?(mode)
  puts ""
  print c("  DoorLockAddress configurado en Savant (Enter = #{savant_id}): ", :yellow)
  input_id = $stdin.gets.to_s.strip
  input_id = savant_id if input_id.empty?
  run_savant_diagnostics(token, device_uuid, lock_item_uuid, input_id)
end

if %w[1 3].include?(mode)
  broadcast_thread = start_broadcast(token, device_uuid) do |new_val|
    current_status = new_val
    puts ""
    puts c("  📡 BROADCAST → #{new_val == 'secured' ? '🔒 CERRADA' : '🔓 ABIERTA'}", :yellow)
    print c("  > ", :white)
  end

  puts ""
  puts c("  Estado: #{current_status == 'secured' ? '🔒 CERRADA' : '🔓 ABIERTA'}",
         current_status == 'secured' ? :green : :red)
  puts c("  [O] Abrir  [C] Cerrar  [S] Estado  [R] Token  [Q] Salir", :white)
  print c("  > ", :white)

  loop do
    begin
      input = $stdin.getch.upcase rescue $stdin.gets.to_s.strip.upcase
      next if input.empty?
      case input
      when 'O'
        puts ""
        send_lock_cmd(token, lock_item_uuid, 'unsecured')
        sleep 5
        current_status = get_lock_value(token, device_uuid)
        puts c("  Estado: #{current_status == 'secured' ? '🔒 CERRADA' : '🔓 ABIERTA'}", :green)
      when 'C'
        puts ""
        send_lock_cmd(token, lock_item_uuid, 'secured')
        sleep 5
        current_status = get_lock_value(token, device_uuid)
        puts c("  Estado: #{current_status == 'secured' ? '🔒 CERRADA' : '🔓 ABIERTA'}", :green)
      when 'S'
        current_status = get_lock_value(token, device_uuid)
        puts c("\n  Estado: #{current_status == 'secured' ? '🔒 CERRADA' : '🔓 ABIERTA'}", :green)
      when 'R'
        token = get_token(true)
        ok "Token refrescado."
      when 'Q', "\u0003"
        broadcast_thread&.kill rescue nil
        break
      end
      print c("  > ", :white)
    rescue Interrupt
      broadcast_thread&.kill rescue nil
      break
    end
  end
end

puts ""
puts c("=" * 62, :bold)
puts c("  RESUMEN FINAL", :bold)
puts c("=" * 62, :bold)
puts c("  DoorLockAddress:       #{savant_id}", :green)
puts c("  Item UUID (door_lock): #{lock_item_uuid}", :cyan)
puts c("  Device UUID:           #{device_uuid}", :cyan)
puts c("  Config guardada en:    #{CONFIG_FILE}", :white)
puts ""