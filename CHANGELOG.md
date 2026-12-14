# Historial de cambios

Formato basado en [Keep a Changelog](https://keepachangelog.com/es-ES/1.1.0/) ·
[versionado semántico](https://semver.org/lang/es/).

## [1.0.0] - 2026-12-13

Primera versión pública.

### Agregado
- `bridge/rubi_server.rb` y `bridge/rubi_direct.sh`: Script Bridge nativo para ejecutar drivers
  Ruby de perfiles Savant sin `irb`.
- `herramientas/ezlo_tool.rb`: instalación, control interactivo de cerraduras y diagnóstico
  de la integración Ezlo ⇄ Savant.
- `mantenimiento/savant_maintenance.sh`: monitor de memoria, swap y CPU con reinicios
  automáticos y semanales del Savant Pro Host.
- Pruebas automáticas y CI en Linux y macOS.

### Seguridad (respecto a las versiones internas)
- Bridge: validación de nombres y opciones con listas blancas, sin pasar datos por la shell
  y con scripts temporales en un directorio privado (0700).
- Herramienta: configuración y token en `~/.ezlo/` con permisos 0600 (antes el token quedaba
  en `/tmp`); las claves de Ezlo se leen del perfil o del entorno, no van en el código.
- Mantenimiento: directorio y script del monitor propiedad de root (antes `chmod 777`, lo que
  permitía a cualquier usuario local ejecutar código como root).

[1.0.0]: https://github.com/Edwinbm/savant-ezlo-bridge/releases/tag/v1.0.0
