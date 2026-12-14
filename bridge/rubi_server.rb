#!/usr/bin/env ruby
# frozen_string_literal: true
#
# rubi_server.rb: Script Bridge para Savant (reemplazo nativo del mecanismo irb)
#
# Savant ejecuta los drivers Ruby de sus perfiles XML pidiendo a un "script bridge" local que
# extraiga el script embebido en el perfil (después de la marca #splitScript) y lo lance.
# Este servidor:
#   1. Escucha en 127.0.0.1:25809, el canal de control que Savant abre con la acción CONNECT
#   2. Escucha en 127.0.0.1:25768, donde el perfil del hub pide "cmd:run_script"
#   3. Extrae el script del perfil y lo ejecuta, con la conexión como entrada y salida
#
# Seguridad (diferencias con el bridge original):
#   - Solo escucha en 127.0.0.1.
#   - Valida el nombre del perfil y las opciones con listas blancas, sin pasar nada por la shell.
#   - Extrae el script en Ruby, sin cat ni grep, y lo guarda en un directorio temporal privado
#     (0700), no en /tmp/<nombre> (ruta predecible y vulnerable a ataques de symlink).
#
# Variables de entorno opcionales (útiles para pruebas):
#   RUBI_PROFILE_FOLDER, RUBI_PORT_CONTROL (25809), RUBI_PORT_SCRIPT (25768), RUBI_LOG

require 'socket'
require 'rbconfig'
require 'tmpdir'
require 'fileutils'

module RubiBridge
  PATRON = /\Acmd:run_script&prg:(?<prg>\w+)(?:&file:(?<fnm>[^&]+?)\.xml)?(?:&options:(?<ops>.+))?\z/.freeze
  NOMBRE_SEGURO = /\A[\w.\- ]{1,100}\z/.freeze
  OPCION_SEGURA = /\A[\w.:=,@\/\-]{1,200}\z/.freeze
  MARCA = 'splitScript'

  module_function

  def carpeta_perfiles
    env = ENV['RUBI_PROFILE_FOLDER']
    base = env && !env.empty? ? env : (Dir.glob('/Users/*/*.rpmConfig/componentProfiles').first ||
                                         '/Users/RPM/default.rpmConfig/componentProfiles')
    File.join(base, '')
  end

  # Devuelve {archivo:, opciones: [...]} o lanza ArgumentError con el motivo.
  def interpretar(linea)
    m = PATRON.match(linea.to_s.strip)
    raise ArgumentError, 'patrón no reconocido' unless m
    archivo = m[:fnm]
    raise ArgumentError, 'no se especificó archivo' unless archivo
    raise ArgumentError, "nombre de perfil no permitido: #{archivo.inspect}" unless archivo.match?(NOMBRE_SEGURO) && !archivo.include?('..')

    opciones = m[:ops].to_s.split(' ').reject(&:empty?)
    opciones.each do |o|
      raise ArgumentError, "opción no permitida: #{o.inspect}" unless o.match?(OPCION_SEGURA)
    end
    { archivo: archivo, opciones: opciones }
  end

  # Devuelve el texto desde la línea que contiene la marca #splitScript (como el grep original).
  def extraer_script(ruta_xml)
    lineas = File.readlines(ruta_xml)
    i = lineas.index { |l| l.include?(MARCA) }
    raise ArgumentError, "el perfil no contiene ##{MARCA}" unless i
    lineas[i..-1].join
  end
end

if __FILE__ == $PROGRAM_NAME
  PUERTO_CONTROL = Integer(ENV.fetch('RUBI_PORT_CONTROL', '25809'))
  PUERTO_SCRIPT  = Integer(ENV.fetch('RUBI_PORT_SCRIPT', '25768'))
  LOG            = ENV.fetch('RUBI_LOG', '/tmp/rubi_direct.log')
  CARPETA        = RubiBridge.carpeta_perfiles
  TMP_PRIVADO    = Dir.mktmpdir('rubi_bridge_') # permisos 0700

  def log(msg)
    linea = "[#{Time.now.strftime('%H:%M:%S')}] #{msg}"
    puts linea
    File.open(LOG, 'a') { |f| f.puts linea }
  rescue StandardError
    nil
  end

  def atender_script(conn)
    linea = conn.gets("\r")
    return log('25768: conexión cerrada sin datos') unless linea

    log "25768 recibió: #{linea.strip}"
    pedido = RubiBridge.interpretar(linea)
    ruta = File.join(CARPETA, "#{pedido[:archivo]}.xml")
    script = RubiBridge.extraer_script(ruta)
    destino = File.join(TMP_PRIVADO, pedido[:archivo].tr(' ', '_'))
    File.write(destino, script, perm: 0o600)
    log "Script extraído de #{ruta} (#{script.bytesize} bytes)"

    pid = Process.spawn(RbConfig.ruby, destino, *pedido[:opciones],
                        in: conn, out: conn, err: %i[child out])
    Process.detach(pid)
    log "Script lanzado, PID #{pid}"
  rescue ArgumentError, Errno::ENOENT => e
    log "25768 rechazado: #{e.message}"
    conn.puts 'Uso: cmd:run_script&prg:<programa>&file:<perfil>.xml[&options:<opciones>]' rescue nil
  rescue StandardError => e
    log "Error atendiendo 25768: #{e.class}: #{e.message}"
  ensure
    conn.close rescue nil
  end

  Process.setproctitle('rubi_direct')
  at_exit { FileUtils.remove_entry(TMP_PRIVADO) rescue nil }
  log "rubi_server.rb iniciando (PID #{Process.pid}) · Ruby #{RUBY_VERSION} · perfiles: #{CARPETA}"

  servidor_script = TCPServer.new('127.0.0.1', PUERTO_SCRIPT)
  log "Servidor #{PUERTO_SCRIPT} escuchando (perfil del hub)"

  begin
    servidor_control = TCPServer.new('127.0.0.1', PUERTO_CONTROL)
    log "Servidor #{PUERTO_CONTROL} escuchando (Savant M2)"
    Thread.new do
      loop do
        conn = servidor_control.accept
        log "#{PUERTO_CONTROL}: Savant conectado"
        Thread.new(conn) do |c|
          begin
            loop { break unless c.read(1) } # mantener viva la sesión hasta que Savant cierre
          rescue StandardError
            nil
          end
          log "#{PUERTO_CONTROL}: sesión cerrada"
          c.close rescue nil
        end
      rescue StandardError => e
        log "#{PUERTO_CONTROL} error: #{e.message}"
        sleep 1
      end
    end
  rescue Errno::EADDRINUSE
    log "Puerto #{PUERTO_CONTROL} en uso: continúo solo con #{PUERTO_SCRIPT}"
  end

  loop do
    conn = servidor_script.accept
    Thread.new(conn) { |c| atender_script(c) }
  rescue StandardError => e
    log "#{PUERTO_SCRIPT} error: #{e.message}"
    sleep 1
  end
end
