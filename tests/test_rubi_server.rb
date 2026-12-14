# frozen_string_literal: true
# Pruebas del Script Bridge: interpretación segura de pedidos y prueba de punta a punta.
#   ruby tests/test_rubi_server.rb
require 'minitest/autorun'
require 'socket'
require 'tmpdir'
require 'rbconfig'
require_relative '../bridge/rubi_server'

class TestInterpretar < Minitest::Test
  def test_pedido_valido
    r = RubiBridge.interpretar("cmd:run_script&prg:ruby&file:ezlo_hub.xml\r")
    assert_equal 'ezlo_hub', r[:archivo]
    assert_empty r[:opciones]
  end

  def test_pedido_con_opciones
    r = RubiBridge.interpretar('cmd:run_script&prg:ruby&file:ezlo hub.xml&options:--debug nivel=2')
    assert_equal 'ezlo hub', r[:archivo]
    assert_equal ['--debug', 'nivel=2'], r[:opciones]
  end

  def test_rechaza_path_traversal
    assert_raises(ArgumentError) { RubiBridge.interpretar('cmd:run_script&prg:ruby&file:../../etc/passwd.xml') }
  end

  def test_rechaza_inyeccion_en_nombre
    assert_raises(ArgumentError) { RubiBridge.interpretar('cmd:run_script&prg:ruby&file:x";touch /tmp/pwn;".xml') }
  end

  def test_rechaza_inyeccion_en_opciones
    ['; rm -rf ~', '$(id)', '`id`', 'a|b', 'a&&b', "a\nb"].each do |o|
      assert_raises(ArgumentError, o) { RubiBridge.interpretar("cmd:run_script&prg:ruby&file:ok.xml&options:#{o}") }
    end
  end

  def test_rechaza_sin_archivo_o_patron
    assert_raises(ArgumentError) { RubiBridge.interpretar('cmd:run_script&prg:ruby') }
    assert_raises(ArgumentError) { RubiBridge.interpretar('hola') }
  end

  def test_extraer_script
    Dir.mktmpdir do |d|
      f = File.join(d, 'p.xml')
      File.write(f, "<component>\n<x/>\n#splitScript\nputs 1\n")
      assert_equal "#splitScript\nputs 1\n", RubiBridge.extraer_script(f)
      File.write(f, '<component/>')
      assert_raises(ArgumentError) { RubiBridge.extraer_script(f) }
    end
  end
end

class TestPuntaAPunta < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    File.write(File.join(@dir, 'demo.xml'),
               "<component/>\n#splitScript\nputs \"hola desde el perfil \#{ARGV.join(',')}\"\n")
    @p_control = 40_000 + rand(5000)
    @p_script = @p_control + 1
    @log = File.join(@dir, 'bridge.log')
    env = { 'RUBI_PROFILE_FOLDER' => @dir, 'RUBI_PORT_CONTROL' => @p_control.to_s,
            'RUBI_PORT_SCRIPT' => @p_script.to_s, 'RUBI_LOG' => @log }
    server = File.expand_path('../bridge/rubi_server.rb', __dir__)
    @pid = Process.spawn(env, RbConfig.ruby, server, out: File::NULL, err: File::NULL)
    50.times do
      break if (TCPSocket.new('127.0.0.1', @p_script).close rescue false).nil?
      sleep 0.1
    end
  end

  def teardown
    Process.kill('TERM', @pid) rescue nil
    Process.wait(@pid) rescue nil
    FileUtils.remove_entry(@dir) rescue nil
  end

  def pedir(linea)
    s = TCPSocket.new('127.0.0.1', @p_script)
    s.write(linea + "\r")
    s.close_write
    s.read.to_s
  ensure
    s&.close
  end

  def test_ejecuta_el_script_del_perfil
    assert_includes pedir('cmd:run_script&prg:ruby&file:demo.xml&options:a b'), 'hola desde el perfil a,b'
  end

  def test_rechaza_pedido_malicioso_sin_ejecutar_nada
    marca = File.join(@dir, 'pwn')
    respuesta = pedir("cmd:run_script&prg:ruby&file:demo.xml&options:;touch #{marca}")
    assert_includes respuesta, 'Uso:'
    sleep 0.3
    refute File.exist?(marca), 'se ejecutó un comando inyectado'
  end

  def test_canal_de_control_acepta_conexion
    TCPSocket.new('127.0.0.1', @p_control).close
    pass
  end
end
