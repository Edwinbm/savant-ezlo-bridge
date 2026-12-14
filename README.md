# 🏠 Savant ⇄ Ezlo Bridge

[![Pruebas](https://github.com/Edwinbm/savant-ezlo-bridge/actions/workflows/pruebas.yml/badge.svg)](https://github.com/Edwinbm/savant-ezlo-bridge/actions/workflows/pruebas.yml)
[![Licencia: MIT](https://img.shields.io/badge/licencia-MIT-green.svg)](LICENSE)
![Ruby](https://img.shields.io/badge/ruby-2.7%2B-CC342D?logo=ruby&logoColor=white)
![Bash](https://img.shields.io/badge/bash-macOS-4EAA25?logo=gnubash&logoColor=white)
![Savant](https://img.shields.io/badge/Savant-Pro_Host-333333)
![Ezlo](https://img.shields.io/badge/Ezlo-Atom%20%7C%20Plus%20%7C%20Secure-0A7CFF)

Herramientas para **integrar hubs Ezlo** (Atom, Plus, Secure) **con sistemas de domótica Savant**
y para mantener estable el **Savant Pro Host**. Con ellas se controlan cerraduras, luces, clima y
puertas de garaje Z-Wave desde Savant. Están probadas en instalaciones reales.

> 🇺🇸 *Tools to integrate Ezlo hubs with Savant home automation: a hardened native Ruby "script
> bridge" for Savant profile drivers, an interactive installer/diagnostics CLI for Ezlo door locks,
> and a self-healing maintenance monitor for the Savant Pro Host (macOS).*

## 🧩 Cómo funciona

```mermaid
flowchart LR
    S[Savant Pro Host<br/>RacePoint] -- "CONNECT (25809)" --> B[rubi_server.rb<br/>Script Bridge]
    P[Perfil ezlo_hub.xml<br/>en Savant] -- "cmd:run_script (25768)" --> B
    B -- "extrae y lanza el driver Ruby<br/>del perfil (#splitScript)" --> D[Driver Ezlo]
    D -- "HTTPS local + broadcasts" --> H[Hub Ezlo<br/>Z-Wave]
    D -- "token" --> C[(Ezlo Cloud)]
    T[ezlo_tool.rb] -. "instala, diagnostica<br/>y prueba" .-> B & H
    M[savant_maintenance.sh] -. "monitorea memoria/CPU<br/>y reinicia" .-> S
```

Savant ejecuta los drivers Ruby embebidos en sus perfiles XML a través de un *script bridge*.
`rubi_server.rb` es un bridge nativo, más estable y seguro que el mecanismo con `irb`. Arranca
al encender el equipo como LaunchDaemon y no depende de que haya una sesión iniciada.

## 📦 Contenido

| Carpeta | Archivo | Para qué sirve |
|---|---|---|
| `bridge/` | `rubi_server.rb` | Script Bridge: escucha en `127.0.0.1:25809` y `:25768`, extrae y ejecuta el driver del perfil |
| `bridge/` | `rubi_direct.sh` | Lanza el bridge y espera a que abra sus puertos |
| `herramientas/` | `ezlo_tool.rb` | Asistente: instala perfil, bridge y LaunchDaemon; autentica con Ezlo; controla cerraduras en vivo; diagnostica la integración |
| `mantenimiento/` | `savant_maintenance.sh` | Monitor del Pro Host: reinicia por presión de memoria, swap o CPU, y semanalmente; soft/hard reboot desde Blueprint |

## 🚀 Uso

**Requisitos:** Savant Pro Host en macOS, hub Ezlo en la misma red y el perfil del driver Ezlo
para Savant (`ezlo_hub.xml`), que no viene incluido en este repositorio.

```bash
# 1. Coloca ezlo_hub.xml junto a los scripts y ejecuta el asistente
cp bridge/* herramientas/ezlo_tool.rb /ruta/de/trabajo/
ruby /ruta/de/trabajo/ezlo_tool.rb
```

El asistente:
1. Pide la IP del hub, el usuario y el serial, y los guarda en `~/.ezlo/config.json` con permisos 0600.
2. Instala el perfil en `componentProfiles`.
3. Instala el bridge y un LaunchDaemon para que arranque al encender el equipo.
4. Se autentica con Ezlo.
5. Encuentra las cerraduras y ofrece **control en vivo** (abrir, cerrar, estado por broadcast) o un **diagnóstico completo**: IDs de Savant, puertos, LaunchDaemon y logs.

```bash
# Monitor de mantenimiento del Pro Host
sudo ./mantenimiento/savant_maintenance.sh install   # instala el servicio
./mantenimiento/savant_maintenance.sh status         # memoria, swap, CPU y umbrales
```

Desde **Savant Blueprint** (Run Shell Script):
`sudo /usr/local/savant-maintenance/savant_maintenance.sh soft_reboot` (o `restart`).

## 🛡️ Seguridad

Antes de publicar estas herramientas les hice una auditoría de seguridad
([metodología](https://github.com/Edwinbm/auditoria-seguridad-web/blob/main/docs/metodologia.md))
y corregí lo siguiente:

| Componente | Riesgo encontrado | Corrección |
|---|---|---|
| Bridge | Nombre de perfil y opciones recibidos por red se pasaban a la shell (inyección de comandos) y se escribía en `/tmp/<nombre>` (symlink) | Listas blancas, `spawn` sin shell, directorio temporal privado 0700 |
| Mantenimiento | El monitor corre como root desde un directorio `chmod 777`: cualquier usuario podía reemplazar el script y obtener root | Directorio y script `root:wheel 755`; solo log/estado/triggers escribibles por su grupo |
| Herramienta | Token de Ezlo cacheado en `/tmp`, legible por otros usuarios | `~/.ezlo/` con permisos 0600 |
| Herramienta | Credenciales interpoladas en comandos de shell | `Net::HTTP` y `curl` con lista de argumentos |
| Herramienta | Claves de la API de Ezlo escritas en el código | Se leen del perfil o de `EZLO_MMS_SALT` / `EZLO_APP_KEY` |

Las pruebas (`tests/`) verifican que el bridge **rechace** path traversal e inyección de comandos.

## 🧪 Pruebas

```bash
ruby tests/test_rubi_server.rb
```

Corren en GitHub Actions en Linux y macOS, con Ruby 2.7 y 3.3, junto con revisión de sintaxis y ShellCheck.

## 👤 Autor

**Ing. Edwin Bautista Martinez** · Ebs Technology Srl. Domótica, integración de sistemas y
ciberseguridad · [github.com/Edwinbm](https://github.com/Edwinbm) · ing.edwinbm@gmail.com

## Licencia

[MIT](LICENSE). Savant, Ezlo y M2 son marcas de sus respectivos dueños; este proyecto no está
afiliado a ellos.
