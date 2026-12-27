# Homelab Docker

Colección de stacks de Docker Compose independientes para un homelab en Raspberry Pi 5.

## Despliegue

Requisitos: Linux de 64 bits (amd64 o arm64), Docker con Compose 2.24.4 o posterior y tu usuario en el grupo `docker`.

```bash
git clone https://github.com/JRobertoMA/docker-environment.git
cd docker-environment
./deploy.sh
```

El menú muestra los servicios y su estado; eliges cuáles y el script pregunta lo que falte, crea las redes y los `.env`, los arranca y espera a que estén sanos.

| Comando | Qué hace |
|---|---|
| `./deploy.sh` | Menú interactivo |
| `./deploy.sh mariadb adminer` | Despliega solo esos servicios |
| `./deploy.sh --check` | Busca conflictos sin cambiar nada |
| `./deploy.sh --status` | Estado de cada servicio |
| `./deploy.sh --firewall` | Propone y aplica el firewall (ufw, pide sudo) |
| `./deploy.sh --all --yes` | Todo sin preguntas: valores propuestos y contraseñas generadas |

A tener en cuenta:

- **No toca contenedores de otra carpeta.** Si ya existe un `mariadb` creado desde otro sitio, lo indica y lo omite.
- **Se puede repetir.** Conserva lo que ya esté en los `.env` y solo pregunta lo que falte. Las contraseñas quedan en el `.env` de cada servicio (modo 600).
- **No actualiza imágenes** ya descargadas, solo baja las que falten.
- **Hardware:** si faltan dispositivos de la Raspberry (GPIO, UART, GPU), los quita con un `docker-compose.override.yml` local, sin modificar los archivos versionados.
- **Carpetas o discos extra, opcionales.** Jellyfin y JDownloader usan una sola carpeta (`/media/1` y `/output`). Al crear su `.env`, el script ofrece añadir más (`MEDIA_DIR_2`, `DOWNLOADS_DIR_2`…), que monta como `/media/2`, `/output-2`… en el mismo override. Para añadirlas después, escribe la variable en el `.env` y vuelve a ejecutar el script.
- **Discos externos:** avisa si una carpeta está en un disco sin montar, o en uno que no está en `/etc/fstab` (tras reiniciar los contenedores arrancarían sin él), y propone la línea de `fstab` con `nofail,x-systemd.before=docker.service` para que Docker lo espere.
- **Firewall:** al terminar revisa si el equipo tiene IP pública (IPv4 o IPv6) y, si no hay firewall activo, propone configurar ufw (`./deploy.sh --firewall` lo repite cuando quieras). Deja entrar desde tu red local SSH y los servicios que usan la red del equipo, y limita los puertos de Docker a redes privadas con una regla `DOCKER-USER` en `/etc/ufw/after.rules`, porque Docker se salta las reglas normales de ufw. Guarda una copia en `/etc/ufw/after.rules.antes-de-deploy`.
- **No restaura datos** ni configura túneles o copias de seguridad.

## Desinstalación

```bash
./uninstall.sh
```

Eliges los servicios y qué hacer con ellos:

| Opción | Qué hace | Equivale a |
|---|---|---|
| 1. Detener | Los para; `./deploy.sh` los vuelve a arrancar tal cual | `./uninstall.sh --stop` |
| 2. Quitar los contenedores (por defecto) | Conserva configuración, datos y `.env` | `./uninstall.sh --yes <servicios>` |
| 3. Quitar contenedores e imágenes | Además libera el disco de las imágenes | `./uninstall.sh --images` |
| 4. Borrar todo | Además borra lo que generaron en su carpeta: configuración, datos y `.env` | `./uninstall.sh --purge` |

- **Solo toca lo desplegado desde esta carpeta**, igual que `deploy.sh`.
- **Borrar todo pide confirmación por servicio:** muestra qué se borra y cuánto ocupa, y hay que escribir el nombre del servicio. Si no lo escribes, conserva los datos. Necesita que la carpeta sea un clon de git, porque así distingue los datos de los archivos del repositorio.
- **Nunca borra** lo que está fuera de la carpeta del servicio (bibliotecas, descargas, discos externos; los lista como conservados), ni `php-apache/htdocs/`, `mariadb/backups/` y `crafty-4/backups/`.
- Al final ofrece borrar las redes compartidas si ya no las usa nadie, y explica cómo deshacer el firewall de `deploy.sh`.

## Redes compartidas

Todos los stacks se conectan a redes Docker **externas** (creadas una sola vez, fuera de cualquier `docker-compose.yml`) en vez de definir redes propias. `deploy.sh` las crea; para hacerlo a mano:

```bash
cd shared-networks && ./create_networks.sh
```

| Red | Subred | Uso |
|---|---|---|
| `infra_net` | 172.30.20.0/24 | Portainer, Mosquitto, JDownloader2 |
| `media_net` | 172.30.10.0/24 | Jellyfin, Immich, Deemix |
| `dev_net` | 172.30.30.0/24 | Apache, MariaDB, Adminer |
| `monitor_net` | 172.30.40.0/24 | OpenSpeedTest, ServerBox Monitor |

Cuatro servicios no usan estas redes porque corren en `network_mode: host`:

- **crafty-4**: necesita un rango amplio de puertos para servidores de Minecraft.
- **homeassistant**: necesita mDNS/discovery en la LAN. Su Mosquitto sí sigue en `infra_net`.
- **transmission**: el mapeo UPnP del puerto de peers (51413) usa multicast, que no sale de una red bridge, e `infra_net` no tiene IPv6.
- **myspeed**: el bridge + NAT de Docker limitaba la velocidad de bajada medida (~300 vs ~1100 Mbps).

Con red host no hay `ports:`: los posibles conflictos de puertos se comprueban contra el host, no contra otros contenedores.
