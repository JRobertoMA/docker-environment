#!/usr/bin/env bash
# Despliegue interactivo del homelab. Uso: ./deploy.sh --help
#
# Principios:
#  - Nunca toca contenedores creados desde otra carpeta: Compose los recrearía
#    apuntando a directorios de datos vacíos.
#  - Nunca sobrescribe un valor ya configurado en un .env ni muestra secretos.
#  - No actualiza imágenes ya descargadas; solo baja las que falten.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
cd "$ROOT" || exit 1
unset COMPOSE_PROJECT_NAME COMPOSE_FILE COMPOSE_PROFILES

# --- Catálogo (el orden es el de despliegue) --------------------------------
STACKS=(portainer mariadb adminer php-apache homeassistant jellyfin immich-app
        transmission jdownloader2 deemix crafty-4 openspeedtest myspeed serverbox-monitor)

declare -A DESC=(
  [portainer]="Panel de administración de Docker"
  [mariadb]="Base de datos MariaDB"
  [adminer]="Cliente web para MariaDB"
  [php-apache]="Servidor web Apache + PHP (se compila, tarda)"
  [homeassistant]="Domótica: Home Assistant + Mosquitto (MQTT)"
  [jellyfin]="Servidor multimedia"
  [immich-app]="Fotos y vídeos: Immich + Postgres"
  [transmission]="Cliente de torrents"
  [jdownloader2]="Gestor de descargas"
  [deemix]="Descarga de música"
  [crafty-4]="Servidores de Minecraft"
  [openspeedtest]="Test de velocidad de la LAN"
  [myspeed]="Historial de velocidad de Internet"
  [serverbox-monitor]="Métricas para la app ServerBox"
)
declare -A URL=(
  [portainer]="https://%s:9443" [mariadb]="%s:3306" [adminer]="http://%s:8080"
  [php-apache]="http://%s:81" [homeassistant]="http://%s:8123" [jellyfin]="http://%s:8096"
  [immich-app]="http://%s:2283" [transmission]="http://%s:9091" [jdownloader2]="http://%s:5800"
  [deemix]="http://%s:6595" [crafty-4]="https://%s:8443" [openspeedtest]="http://%s:3001"
  [myspeed]="http://%s:5216" [serverbox-monitor]="http://%s:3770"
)
# Puertos de los stacks con network_mode: host (no aparecen en ports:)
declare -A HOST_PORTS=([homeassistant]="8123" [transmission]="9091 51413" [crafty-4]="8443" [myspeed]="5216")
# Segundos máximos de espera hasta que todo esté sano (por defecto, 120)
declare -A WAIT=([mariadb]=180 [homeassistant]=240 [immich-app]=420 [php-apache]=60)
declare -A NOTE=(
  [portainer]="Crea el usuario administrador en los primeros minutos: si no, Portainer se bloquea y hay que reiniciarlo."
  [mariadb]="Usuario y contraseñas en mariadb/.env"
  [homeassistant]="Mosquitto acepta conexiones sin contraseña (allow_anonymous): no expongas el 1883 fuera de la LAN."
  [immich-app]="La primera cuenta que se registra es la administradora."
  [transmission]="Usuario y contraseña en transmission/.env"
  [crafty-4]="Credenciales iniciales en crafty-4/config/default-creds.txt"
  [serverbox-monitor]="Credenciales iniciales en serverbox-monitor/data/initial-admin-credentials.txt (bórralo tras cambiarlas)."
)
# Variables que se dejan con el valor de .env.example sin preguntar
KEEP_DEFAULT=" DB_USERNAME DB_DATABASE_NAME DB_DATA_LOCATION IMMICH_VERSION TZ "
# Carpetas extra opcionales: "VARIABLE servicio ruta_dentro" (%d = 2, 3...)
declare -A EXTRA=([jellyfin]="MEDIA_DIR jellyfin /media/%d" [jdownloader2]="DOWNLOADS_DIR jdownloader-2 /output-%d")

# --- Utilidades --------------------------------------------------------------
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
  B=$'\e[1m' D=$'\e[2m' R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' C=$'\e[36m' N=$'\e[0m'
else B='' D='' R='' G='' Y='' C='' N=''; fi
ok()    { printf '  %s✔%s %s\n' "$G" "$N" "$*"; }
warn()  { printf '  %s⚠%s %s\n' "$Y" "$N" "$*"; }
err()   { printf '  %s✘%s %s\n' "$R" "$N" "$*" >&2; }
title() { printf '\n%s%s%s\n' "$B$C" "$*" "$N"; }
die()   { err "$*"; exit 1; }

YES=0 FW_ONLY=0
TMPFILES=()
cleanup() { ((${#TMPFILES[@]})) && rm -f "${TMPFILES[@]}"; return 0; }
trap cleanup EXIT
trap 'echo; err "Cancelado. Lo ya desplegado sigue en marcha; puedes volver a ejecutar el script."; exit 130' INT TERM

confirm() { # confirm "pregunta" [s|n]   -> con --yes acepta siempre
  local def=${2:-s} hint a
  ((YES)) && return 0
  [[ $def == s ]] && hint="S/n" || hint="s/N"
  while :; do
    read -r -p "  $1 [$hint] " a || { echo; exit 130; }
    case "${a:-$def}" in [sSyY]*) return 0 ;; [nN]*) return 1 ;; esac
  done
}

gen_secret() { LC_ALL=C tr -dc 'A-Za-z0-9' 2>/dev/null </dev/urandom | head -c 28 || true; }
lan_ip()     { local i; i=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -nE 's/.* src ([0-9.]+).*/\1/p' | head -1); echo "${i:-localhost}"; }
short_host() { local h; h=$(uname -n); echo "${h%%.*}"; }
known()      { local s; for s in "${STACKS[@]}"; do [[ $s == "$1" ]] && return 0; done; return 1; }
compose()    { (cd "$ROOT/$1" && shift && docker compose "$@"); }

# --- Lectura estática de los compose (funciona aunque falte el .env) ---------
containers_of() { sed -nE 's/^[[:space:]]+container_name:[[:space:]]*"?([^"[:space:]]+).*/\1/p' "$1/docker-compose.yml"; }
ports_of() {
  sed -nE 's/^[[:space:]]+-[[:space:]]*["'\'']?([0-9]+):[0-9]+.*/\1/p' "$1/docker-compose.yml"
  [[ -n ${HOST_PORTS[$1]:-} ]] && tr ' ' '\n' <<<"${HOST_PORTS[$1]}"
  return 0
}
networks_of() { grep -oE '\b(infra|media|dev|monitor)_net\b' "$1/docker-compose.yml" | sort -u; }
devices_of()  { sed -nE 's|^[[:space:]]+-[[:space:]]*"?(/dev/[^:"[:space:]]+):.*|\1|p' "$1/docker-compose.yml"; }

owner_dir() { docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$1" 2>/dev/null; }

# Deja en STATE / BLOCK / NOTICE el diagnóstico del stack
declare -A STATE BLOCK NOTICE RESULT
inspect_stack() {
  local s=$1 c dir p running=0 total=0 used='' d missing=''
  BLOCK[$s]='' NOTICE[$s]=''
  for c in $(containers_of "$s"); do
    docker container inspect "$c" >/dev/null 2>&1 || continue
    dir=$(owner_dir "$c")
    if [[ $dir != "$ROOT/$s" ]]; then
      BLOCK[$s]+="El contenedor «$c» ya existe y es de ${dir:-otro origen (sin Compose)}"$'\n'
    else
      total=$((total + 1))
      [[ $(docker inspect -f '{{.State.Running}}' "$c") == true ]] && running=$((running + 1))
    fi
  done
  if [[ -n ${BLOCK[$s]} ]]; then STATE[$s]=ajeno
  elif ((total == 0)); then STATE[$s]=nuevo
  elif ((running == total)); then STATE[$s]=activo
  else STATE[$s]=parado; fi

  # Puertos: solo si no hay nada propio en marcha (si lo hay, son suyos)
  if ((running == 0)) && [[ ${STATE[$s]} != ajeno ]] && command -v ss >/dev/null; then
    used=$(ss -Hltn 2>/dev/null | awk '{n=split($4,a,":"); print a[n]}' | sort -u)
    for p in $(ports_of "$s"); do
      grep -qx "$p" <<<"$used" && BLOCK[$s]+="El puerto $p ya está en uso (mira cuál con: sudo ss -ltnp 'sport = :$p')"$'\n'
    done
  fi
  for d in $(devices_of "$s"); do [[ -e $d ]] || missing+=" $d"; done
  [[ -n $missing ]] && NOTICE[$s]+="Este equipo no tiene:$missing. Se desplegará sin ellos."$'\n'
  return 0
}

state_label() {
  case $1 in
    activo) printf '%s● en marcha%s' "$G" "$N" ;; parado) printf '%s● parado%s' "$Y" "$N" ;;
    ajeno)  printf '%s● de otra carpeta%s' "$R" "$N" ;; *) printf '%s○ sin desplegar%s' "$D" "$N" ;;
  esac
}

# --- Comprobaciones del equipo -----------------------------------------------
# --- Firewall ------------------------------------------------------------------
# Docker publica cada puerto en todas las interfaces, por IPv4 y por IPv6.
# Por IPv4 sus reglas van antes que las de ufw (las salta); por IPv6 los
# atiende docker-proxy y ufw sí lo filtra.
FW_MARK="# deploy.sh: contenedores de Docker solo desde redes privadas"
FW_RULES="/etc/ufw/after.rules"
declare -A FW_TCP=([crafty-4]="25565")                    # además de HOST_PORTS
declare -A FW_UDP=([homeassistant]="5353 1900" [transmission]="51413")

is_private4() { [[ $1 =~ ^(10|127)\. || $1 =~ ^192\.168\. || $1 =~ ^172\.(1[6-9]|2[0-9]|3[01])\. || $1 =~ ^169\.254\. || $1 =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; }
public_v4() {
  local a
  for a in $(ip -4 -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4}'); do
    is_private4 "$a" || { echo "$a"; return; }
  done
}
public_v6() { ip -6 -o addr show scope global 2>/dev/null | awk '!/temporary|deprecated/ && $4 !~ /^f[cd]/ {sub(/\/.*/, "", $4); print $4; exit}'; }
lan_cidr()  { ip -4 route 2>/dev/null | awk '/proto kernel/ && $3 !~ /^(docker|br-|veth|tailscale)/ {print $1; exit}'; }
ufw_enabled() { grep -qsE '^ENABLED=yes' /etc/ufw/ufw.conf; }
other_fw() { local u; for u in firewalld nftables pi-fw; do systemctl is-active -q "$u" 2>/dev/null && { echo "$u"; return 0; }; done; return 1; }

check_firewall() { # aviso breve al empezar; la propuesta llega al final
  local v4 v6
  ((FW_ONLY)) && return 0
  ufw_enabled || other_fw >/dev/null && return 0
  v4=$(public_v4) v6=$(public_v6)
  if [[ -n $v4 || -n $v6 ]]; then
    warn "Sin firewall activo y con IP pública (${v4:+IPv4 $v4}${v4:+${v6:+, }}${v6:+IPv6 $v6}): los puertos se verían desde Internet. Al final te propongo configurarlo."
  else
    warn "Sin firewall activo. Si tu router reenvía puertos a este equipo, se verían desde Internet. Al final te propongo configurarlo."
  fi
}

setup_firewall() { # propone y, si aceptas, aplica las reglas con ufw (pide sudo)
  local v4 v6 lan s c on x tcp=() udp=() ssh=0 fw cmds=() block
  title "Firewall"
  v4=$(public_v4) v6=$(public_v6) lan=$(lan_cidr)
  if [[ -n $v4 ]]; then warn "IPv4 pública en el equipo ($v4): sin firewall, los servicios se ven desde Internet."
  else printf '  IPv4 privada: desde Internet solo llegaría lo que tu router reenvíe (DMZ, reenvío de puertos o UPnP).\n'; fi
  if [[ -n $v6 ]]; then warn "IPv6 pública ($v6): muchos routers no filtran la IPv6 entrante."
  else printf '  Sin IPv6 pública.\n'; fi
  if fw=$(other_fw); then ok "$fw está activo: comprueba que solo deje entrar a tu red local ($lan)."; return 0; fi
  if ! command -v ufw >/dev/null; then
    warn "No encuentro ufw. Instálalo (en Debian/Ubuntu: sudo apt install ufw) y ejecuta ./deploy.sh --firewall"; return 0
  fi
  [[ -n $lan ]] || { warn "No pude averiguar tu red local: configura el firewall a mano."; return 0; }
  if [[ $(docker info -f '{{.FirewallBackend.Driver}}' 2>/dev/null) == nftables ]]; then
    warn "Docker usa nftables como firewall: la regla DOCKER-USER de ufw no le afecta. Limita sus puertos a mano."; return 0
  fi
  # Lo que debe seguir entrando desde la LAN: SSH y los servicios con la red del host
  [[ -n $(ss -Hltn 'sport = :22' 2>/dev/null) ]] && ssh=1
  on=" $(docker ps --format '{{.Names}}' | tr '\n' ' ') "
  for s in "${STACKS[@]}"; do
    for c in $(containers_of "$s"); do
      [[ $on == *" $c "* ]] || continue
      read -ra x <<<"${HOST_PORTS[$s]:-} ${FW_TCP[$s]:-}"; tcp+=("${x[@]}")
      read -ra x <<<"${FW_UDP[$s]:-}"; udp+=("${x[@]}")
      break
    done
  done
  mapfile -t tcp < <(printf '%s\n' "${tcp[@]}" | grep . | sort -un)
  mapfile -t udp < <(printf '%s\n' "${udp[@]}" | grep . | sort -un)
  ((ssh)) && cmds+=("ufw allow from $lan to any port 22 proto tcp comment 'SSH LAN (deploy.sh)'")
  ((${#tcp[@]})) && cmds+=("ufw allow from $lan proto tcp to any port $(IFS=,; echo "${tcp[*]}") comment 'homelab LAN (deploy.sh)'")
  ((${#udp[@]})) && cmds+=("ufw allow from $lan proto udp to any port $(IFS=,; echo "${udp[*]}") comment 'homelab LAN (deploy.sh)'")
  echo
  printf '  Propuesta con ufw (pide tu contraseña de sudo):\n'
  printf '   · Bloquear todo lo que entra salvo lo que se permita aquí.\n'
  ((ssh)) && printf '   · Permitir SSH (22) desde %s, para no perder el acceso desde tu red.\n' "$lan"
  ((${#tcp[@]} + ${#udp[@]})) && printf '   · Permitir desde %s los servicios con la red del equipo: %s\n' "$lan" "${tcp[*]}${udp[*]:+ y UDP ${udp[*]}}"
  printf '   · Puertos de Docker solo desde redes privadas (LAN, Docker y Tailscale), con una regla\n     DOCKER-USER en %s: Docker se salta las reglas normales de ufw.\n' "$FW_RULES"
  printf '   %sUn servicio que quieras en Internet: mejor con un túnel (Cloudflare, Tailscale) que abriendo puertos.%s\n' "$D" "$N"
  if ((YES)); then printf '\n  %sCon --yes no toco el firewall: ejecuta ./deploy.sh --firewall%s\n' "$D" "$N"; return 0; fi
  confirm "¿Aplicarlo ahora?" || { printf '  %sCuando quieras: ./deploy.sh --firewall%s\n' "$D" "$N"; return 0; }
  sudo -v || { err "Sin sudo no puedo configurar el firewall."; return 1; }
  for c in "${cmds[@]}"; do eval "sudo $c" >/dev/null || { err "Falló: sudo $c"; return 1; }; done
  block=$(printf '%s\n' "$FW_MARK" '*filter' ':DOCKER-USER - [0:0]' \
    '-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN' \
    '-A DOCKER-USER -s 10.0.0.0/8 -j RETURN' '-A DOCKER-USER -s 172.16.0.0/12 -j RETURN' \
    '-A DOCKER-USER -s 192.168.0.0/16 -j RETURN' '-A DOCKER-USER -s 100.64.0.0/10 -j RETURN' \
    '-A DOCKER-USER -m conntrack --ctstate NEW -j DROP' 'COMMIT' '# fin deploy.sh')
  if ! sudo grep -qF "$FW_MARK" "$FW_RULES"; then
    sudo cp -p "$FW_RULES" "$FW_RULES.antes-de-deploy" &&
      printf '\n%s\n' "$block" | sudo tee -a "$FW_RULES" >/dev/null || { err "No pude escribir $FW_RULES"; return 1; }
  fi
  if ufw_enabled; then sudo ufw reload >/dev/null; else sudo ufw --force enable >/dev/null; fi || { err "ufw no pudo cargar las reglas."; return 1; }
  ok "Firewall activo. Copia de las reglas anteriores en $FW_RULES.antes-de-deploy"
  sudo ufw status | sed -n '1p;/deploy.sh/p' | sed 's/^/    /'
}

preflight() {
  title "Equipo"
  command -v docker >/dev/null || die "Docker no está instalado. Guía: https://docs.docker.com/engine/install/"
  docker compose version >/dev/null 2>&1 || die "Falta el plugin Docker Compose v2 (paquete docker-compose-plugin)."
  local e v arch ram free
  if ! e=$(docker info --format '{{.ServerVersion}}' 2>&1); then
    [[ $e == *"permission denied"* ]] &&
      die "Tu usuario no puede usar Docker. Ejecuta: sudo usermod -aG docker $(id -un)  y vuelve a iniciar sesión."
    die "El servicio de Docker no responde. Prueba: sudo systemctl start docker"
  fi
  # Los !override de abajo necesitan Compose >= 2.24.4
  v=$(docker compose version --short | tr -d v)
  [[ $(printf '%s\n' 2.24.4 "$v" | sort -V | head -1) == 2.24.4 ]] || die "Docker Compose $v es antiguo; se necesita 2.24.4 o posterior."
  arch=$(uname -m)
  case $arch in x86_64 | aarch64 | arm64) ;; *) die "Arquitectura $arch no soportada: las imágenes son solo de 64 bits (amd64/arm64)." ;; esac
  ram=$(awk '/MemTotal/{printf "%.0f", $2/1048576}' /proc/meminfo)
  free=$(df -Pk "$ROOT" | awk 'NR==2{printf "%.0f", $4/1048576}')
  ok "Docker $e, Compose $v, $arch, ${ram} GB de RAM, ${free} GB libres"
  ((free < 15)) && warn "Queda poco disco: todas las imágenes juntas ocupan más de 10 GB."
  [[ $(docker info --format '{{.MemoryLimit}}') == true ]] ||
    warn "El kernel no aplica límites de memoria a los contenedores. En Raspberry Pi OS: añade «cgroup_enable=memory cgroup_memory=1» a /boot/firmware/cmdline.txt y reinicia."
  ((EUID == 0)) && warn "Lo estás ejecutando como root: los archivos quedarán a nombre de root. Mejor con tu usuario."
  ((EUID != 0 && EUID != 1000)) && warn "Tu UID es $EUID, pero los compose usan 1000 (PUID/USER_ID): puede haber problemas de permisos en las descargas."
  command -v ss >/dev/null || warn "Falta «ss» (paquete iproute2): no puedo comprobar puertos ocupados."
  check_firewall
  return 0
}

# --- .env --------------------------------------------------------------------
env_has() { grep -qE "^$2=" "$1" 2>/dev/null; }
env_get() { # último valor, sin comillas envolventes
  sed -nE "s/^$2=(.*)$/\1/p" "$1" 2>/dev/null | tail -1 | sed -E "s/^'(.*)'\$/\1/; s/^\"(.*)\"\$/\1/"
}
env_set() { # archivo variable valor
  local f=$1 v=$3 t
  # Entre comillas simples Compose no interpreta $, # ni espacios
  [[ $v =~ ^[A-Za-z0-9_./:,@%+=*-]*$ ]] || v="'$v'"
  t=$(mktemp "$f.XXXXXX") && TMPFILES+=("$t")
  _n=$2 _v=$v awk 'BEGIN{n=ENVIRON["_n"]"="; v=ENVIRON["_v"]}
    index($0,n)==1 {if(!d)print n v; d=1; next} {print} END{if(!d)print n v}' "$f" >"$t" && cat "$t" >"$f"
  rm -f "$t"
}
is_secret() { [[ $1 =~ (PASSWORD|^PASS$|TOKEN|SECRET|API_KEY) ]]; }

# ¿Hay una base de datos previa cuya contraseña no podemos inventar?
has_old_db() {
  local d
  case $1 in mariadb) d=mariadb/data ;; immich-app) d=immich-app/postgres ;; *) return 1 ;; esac
  [[ -d $d ]] || return 1
  [[ ! -r $d || ! -x $d ]] || [[ -n $(ls -A "$d") ]]
}

suggest() { # stack variable valor_de_ejemplo -> valor propuesto
  local ip
  case $2 in
    MARIADB_USER | USER)       id -un ;;
    MYJDOWNLOADER_DEVICE_NAME) short_host ;;
    MYJDOWNLOADER_EMAIL)       ;;
    WHITELIST)
      ip=$(lan_ip); [[ $ip == *.*.*.* ]] && echo "127.0.0.1,172.30.20.1,${ip%.*}.*" || echo "$3" ;;
    HOST_WHITELIST)            echo "$(short_host).local" ;;
    DOWNLOADS_DIR | DOWNLOADS_DIR_*) [[ -d $3 ]] && echo "$3" || echo "$HOME/homelab/descargas" ;;
    MEDIA_DIR_*)               [[ -d $3 ]] && echo "$3" || echo "$HOME/homelab/media-${2##*_}" ;;
    *)                         echo "$3" ;;
  esac
}

# Avisa si la carpeta está en un disco que no volverá solo tras reiniciar
declare -A MOUNT_SEEN=()
check_mount() {
  local mnt fs uuid opts line
  mnt=$(findmnt -no TARGET --target "$1" 2>/dev/null) || return 0
  [[ $mnt =~ ^/(mnt|media|run/media|srv)/ && -z ${MOUNT_SEEN[$mnt]:-} ]] || return 0
  MOUNT_SEEN[$mnt]=1
  opts=$(findmnt --fstab -no OPTIONS --mountpoint "$mnt" 2>/dev/null)
  if [[ -z $opts ]]; then
    fs=$(findmnt -no FSTYPE "$mnt"); uuid=$(lsblk -no UUID "$(findmnt -no SOURCE "$mnt")" 2>/dev/null | head -1)
    line="UUID=${uuid:-<uuid>} ${mnt// /\\040} $fs "
    case $fs in
      exfat | vfat | ntfs*) line+="uid=$(id -u),gid=$(id -g),umask=002," ;;
      *) line+="defaults," ;;
    esac
    warn "$mnt no está en /etc/fstab: tras reiniciar no se montará solo y los contenedores arrancarán sin él."
    printf '    %sAñade a /etc/fstab (y crea la carpeta %s):%s\n    %s%snofail,x-systemd.before=docker.service 0 0%s\n' "$D" "$mnt" "$N" "$B" "$line" "$N"
  elif [[ ,$opts, != *,nofail,* ]]; then
    warn "$mnt está en /etc/fstab sin nofail: si un día falta ese disco, el equipo no terminará de arrancar."
  elif [[ $opts != *x-systemd.before=docker.service* ]]; then
    printf '    %sConsejo: añade x-systemd.before=docker.service a las opciones de %s en /etc/fstab para que Docker espere al disco.%s\n' "$D" "$mnt" "$N"
  fi
}

# Comprueba/crea una carpeta del host. Ruta relativa = respecto al stack.
use_dir() {
  local s=$1 p=$2 abs up
  [[ $p == /* ]] && abs=$p || abs="$ROOT/$s/$p"
  up=$abs; while [[ ! -e $up ]]; do up=$(dirname "$up"); done
  if [[ $abs =~ ^/(mnt|media|run/media)/ && $(stat -c %d "$up") == $(stat -c %d /) ]]; then
    warn "$abs está en el disco del sistema: parece que el disco externo no está montado."
    ((YES)) && return 1
    confirm "¿Usarla de todas formas?" n || return 1
  fi
  check_mount "$up"
  [[ -d $abs ]] && return 0
  [[ -e $abs ]] && { err "$abs existe pero no es una carpeta."; return 1; }
  [[ $p == /* ]] && { confirm "La carpeta $abs no existe. ¿La creo?" || return 1; }
  mkdir -p "$abs" 2>/dev/null || { err "No puedo crear $abs (permisos). Créala con sudo y hazla tuya con chown."; return 1; }
}

ask_value() { # stack variable valor_de_ejemplo ayuda -> REPLY
  local s=$1 var=$2 def again='' olddb=0
  [[ -n $4 ]] && printf '%s%s%s\n' "$D" "$4" "$N"
  if is_secret "$var"; then
    has_old_db "$s" && olddb=1
    while :; do
      if ((YES)); then REPLY=''
      elif ((olddb)); then read -rs -p "  $var (la que ya usaba la base de datos existente): " REPLY || exit 130; echo
      elif [[ $var == MYJDOWNLOADER_* ]]; then read -rs -p "  $var (la de tu cuenta): " REPLY || exit 130; echo; return 0
      else read -rs -p "  $var (Enter = generar una segura): " REPLY || exit 130; echo; fi
      if [[ -z $REPLY ]]; then
        [[ $var == MYJDOWNLOADER_* ]] && return 0
        if ((olddb)); then
          err "Ya hay datos en $s/: una contraseña nueva no funcionaría. Hace falta la original en $s/.env"
          ((YES)) && return 1
          continue
        fi
        REPLY=$(gen_secret); ok "$var generada (guardada en $s/.env)"; return 0
      fi
      [[ $REPLY == *"'"* ]] && { err "No uses comillas simples (')."; continue; }
      [[ $var == DB_PASSWORD && ! $REPLY =~ ^[A-Za-z0-9]+$ ]] && { err "Immich solo admite letras y números aquí."; continue; }
      read -rs -p "  Repítela: " again || exit 130; echo
      [[ $again == "$REPLY" ]] && return 0
      err "No coinciden."
    done
  fi
  def=$(suggest "$s" "$var" "$3")
  while :; do
    if ((YES)); then REPLY=$def
    elif [[ $var == MYJDOWNLOADER_EMAIL ]]; then read -r -p "  $var (opcional, Enter = sin MyJDownloader): " REPLY || exit 130
    else read -r -e -p "  $var [$def]: " REPLY || exit 130; REPLY=${REPLY:-$def}; fi
    [[ ${REPLY:0:2} == \~/ ]] && REPLY="$HOME/${REPLY:2}"
    if [[ $REPLY == *"'"* ]]; then err "No uses comillas simples (')."
    elif [[ $var == *_DIR || $var == *_DIR_* || $var == UPLOAD_LOCATION ]]; then
      use_dir "$s" "$REPLY" && return 0
    elif [[ $var == MARIADB_USER && $REPLY == root ]]; then err "«root» ya existe en MariaDB; elige otro nombre."; ((YES)) && REPLY=homelab && return 0
    else return 0; fi
    ((YES)) && return 1
  done
}

setup_env() {
  local s=$1 ex="$1/.env.example" env="$1/.env" tmp line var val cur help='' fresh=0 nojd=0 changed=0
  [[ -f $ex ]] || return 0
  tmp=$(mktemp "$s/.env.tmp.XXXXXX") || return 1
  TMPFILES+=("$tmp"); chmod 600 "$tmp"
  if [[ -f $env ]]; then cat "$env" >"$tmp"; else cat "$ex" >"$tmp"; fresh=1; fi
  # El descriptor 3 deja libre stdin para las preguntas
  while IFS= read -r line <&3 || [[ -n $line ]]; do
    if [[ $line == \#* ]]; then help+="${help:+$'\n'}  $line"; continue; fi
    [[ $line =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || { help=''; continue; }
    var=${BASH_REMATCH[1]} val=${BASH_REMATCH[2]}
    cur=$(env_get "$tmp" "$var")
    if ((!fresh)) && env_has "$tmp" "$var" && [[ $cur != change-me* ]]; then
      # Ya configurada: solo se valida que las carpetas sigan ahí
      if [[ $var == *_DIR || $var == *_DIR_* || $var == UPLOAD_LOCATION ]]; then use_dir "$s" "$cur" || return 1; fi
    elif [[ $KEEP_DEFAULT == *" $var "* ]]; then
      env_has "$tmp" "$var" || { env_set "$tmp" "$var" "$val"; changed=1; }
    elif ((nojd)) && [[ $var == MYJDOWNLOADER_* ]]; then env_set "$tmp" "$var" ''
    else
      ask_value "$s" "$var" "$val" "$help" || return 1
      env_set "$tmp" "$var" "$REPLY"; changed=1
      [[ $var == MYJDOWNLOADER_EMAIL && -z $REPLY ]] && nojd=1
    fi
    help=''
  done 3<"$ex"
  if [[ -n ${EXTRA[$s]:-} ]]; then
    local pre n v
    read -r pre _ <<<"${EXTRA[$s]}"
    for v in $(extra_vars "$s" "$tmp"); do use_dir "$s" "$(env_get "$tmp" "$v")" || return 1; done
    if ((fresh && !YES)); then
      n=2
      while read -r -p "  ¿Otra carpeta o disco para $s? (ruta; Enter = no): " REPLY || exit 130; [[ -n $REPLY ]]; do
        [[ ${REPLY:0:2} == \~/ ]] && REPLY="$HOME/${REPLY:2}"
        [[ $REPLY == *[:,\']* ]] && { err "La ruta no puede contener «:», «,» ni comillas simples."; continue; }
        use_dir "$s" "$REPLY" || continue
        env_set "$tmp" "${pre}_$n" "$REPLY"; changed=1; n=$((n + 1))
      done
    fi
  fi
  if ((fresh || changed)); then mv "$tmp" "$env" && ok "$s/.env guardado (solo lo puede leer tu usuario)"
  else rm -f "$tmp"; ok "$s/.env ya estaba completo"; fi
  chmod 600 "$env"
}

setup_serverbox() {
  local f=serverbox-monitor/config/config.toml ex=serverbox-monitor/config/config.example.toml token='' chat='' t
  [[ -f $f ]] && { ok "$f ya existe"; return 0; }
  if ((!YES)) && confirm "¿Configurar avisos por Telegram?" n; then
    read -rs -p "  Token del bot: " token || exit 130; echo
    read -r -p "  Chat ID: " chat || exit 130
    [[ $token =~ ^[0-9]+:[A-Za-z0-9_-]+$ && $chat =~ ^-?[0-9]+$ ]] || { err "El token o el chat ID no tienen el formato esperado."; return 1; }
  fi
  t=$(mktemp "$f.XXXXXX") || return 1; TMPFILES+=("$t")
  if [[ -n $token ]]; then
    _t=$token _c=$chat awk '{gsub(/<TELEGRAM_BOT_TOKEN>/,ENVIRON["_t"]); gsub(/<TELEGRAM_CHAT_ID>/,ENVIRON["_c"]); print}' "$ex" >"$t"
  else
    awk '/^\[\[push\]\]/{exit} {print}' "$ex" >"$t" # sin bloque de avisos
  fi
  chmod 600 "$t" && mv "$t" "$f" && ok "$f creado"
}

# --- Adaptación al equipo ----------------------------------------------------
OVERRIDE_MARK="# Generado por deploy.sh"
extra_vars() { # stack archivo_env -> MEDIA_DIR_2 MEDIA_DIR_3... (las que tienen valor)
  local pre
  [[ -n ${EXTRA[$1]:-} && -f $2 ]] || return 0
  read -r pre _ <<<"${EXTRA[$1]}"
  grep -oE "^${pre}_[0-9]+=." "$2" | sed 's/=.$//' | awk -F_ '$NF >= 2' | sort -t_ -k3 -n
}

# Adapta el stack a este equipo con un override local, sin tocar el compose:
# quita los /dev que no existan y añade las carpetas extra opcionales.
setup_override() {
  local s=$1 f="$1/docker-compose.override.yml" d v pre esvc="" target have=() miss=() extra=() vols=''
  for d in $(devices_of "$s"); do if [[ -e $d ]]; then have+=("$d"); else miss+=("$d"); fi; done
  mapfile -t extra < <(extra_vars "$s" "$s/.env")
  if [[ -f $f ]] && ! grep -qF "$OVERRIDE_MARK" "$f"; then
    ((${#miss[@]})) && warn "$f es tuyo y no lo toco; si falla por ${miss[*]}, ajústalo ahí."
    ((${#extra[@]})) && warn "$f es tuyo y no lo toco: monta ahí ${extra[*]}."
    return 0
  fi
  if ((${#miss[@]} + ${#extra[@]} == 0)); then rm -f "$f"; return 0; fi
  if ((${#extra[@]})); then
    read -r pre esvc target <<<"${EXTRA[$s]}"
    vols='    volumes:'$'\n'
    # shellcheck disable=SC2016,SC2059 # ${VAR} es para Compose; target es un formato
    for v in "${extra[@]}"; do vols+=$(printf '      - ${%s}:%s' "$v" "$(printf "$target" "${v##*_}")")$'\n'; done
  fi
  {
    echo "$OVERRIDE_MARK en cada despliegue: no lo edites (para cambios propios, bórrale esta línea)."
    ((${#miss[@]})) && echo "# Este equipo no tiene ${miss[*]}"
    ((${#extra[@]})) && echo "# Carpetas extra de .env: ${extra[*]}"
    echo 'services:'
    if ((${#miss[@]})); then
      printf '  %s:\n' "$s" # el servicio con /dev se llama igual que el stack
      if ((${#have[@]})); then
        echo '    devices: !override'
        for d in "${have[@]}"; do echo "      - $d:$d"; done
      else echo '    devices: !reset []'; fi
      [[ $esvc == "$s" ]] && { printf '%s' "$vols"; vols=''; }
    fi
    [[ -n $vols ]] && printf '  %s:\n%s' "$esvc" "$vols"
  } >"$f"
  ((${#miss[@]})) && warn "Sin ${miss[*]} (lo anoté en $f)"
  ((${#extra[@]})) && ok "Carpetas extra: ${extra[*]}"
  return 0
}

setup_binds() { # crea las carpetas propias; Docker las crearía a nombre de root
  local s=$1 src cfg
  cfg=$(compose "$s" config 2>&1) || { err "El compose de $s no es válido:"; sed 's/^/      /' <<<"$cfg" | tail -5 >&2; return 1; }
  while IFS= read -r src; do
    [[ -e $src ]] && continue
    case $src in
      "$ROOT"/* | */watch) mkdir -p "$src" || { err "No puedo crear $src"; return 1; } ;;
      *) err "Falta $src en este equipo y $s lo necesita."; return 1 ;;
    esac
  done < <(awk '/^ +-? *type: /{b=($NF=="bind")} b && /^ +source: /{sub(/^ +source: /,""); gsub(/^"|"$/,""); print; b=0}' <<<"$cfg")
  # Cambiar PHP_VERSION cambia el nombre del proyecto: hay que retirar el contenedor viejo
  local new old c
  new=$(sed -nE 's/^name: "?([^"]+)"?$/\1/p' <<<"$cfg" | head -1)
  for c in $(containers_of "$s"); do
    old=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c" 2>/dev/null) || continue
    if [[ -n $old && $old != "$new" ]]; then
      confirm "«$c» es de la versión anterior ($old). ¿Lo sustituyo? Los archivos no se borran." || return 1
      docker rm -f "$c" >/dev/null || return 1
    fi
  done
}

setup_networks() {
  local s n need='' want sub out
  for s in "$@"; do need+=" $(networks_of "$s" | tr '\n' ' ')"; done
  [[ -n ${need// /} ]] || return 0
  title "Redes compartidas"
  if ! out=$(bash shared-networks/create_networks.sh 2>&1); then
    err "No se pudieron crear las redes:"; sed 's/^/      /' <<<"$out" >&2
    err "Si dice «Pool overlaps», otra red ya usa esa subred: docker network ls"; return 1
  fi
  for n in $(tr ' ' '\n' <<<"$need" | sort -u); do
    want=$(awk -v n="$n" '$1=="create_net" && $2==n {print $3}' shared-networks/create_networks.sh)
    sub=$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{end}}' "$n")
    if [[ " $sub" == *" $want "* ]]; then ok "$n ($want)"; else warn "$n existe con otra subred (${sub% }, se esperaba $want)"; fi
  done
}

# --- Despliegue --------------------------------------------------------------
wait_healthy() {
  local s=$1 limit=${WAIT[$1]:-120} start=$SECONDS id st pend bad stable=0 ids
  declare -A base=()
  ids=$(compose "$s" ps -aq)
  [[ -n $ids ]] || { err "No se creó ningún contenedor."; return 1; }
  for id in $ids; do base[$id]=$(docker inspect -f '{{.RestartCount}}' "$id"); done
  while :; do
    pend='' bad=''
    for id in $ids; do
      st=$(docker inspect -f '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}|{{.RestartCount}}|{{.Name}}' "$id" 2>/dev/null) || { bad+=" $id"; continue; }
      IFS='|' read -r status health restarts name <<<"$st"
      if ((restarts > ${base[$id]} + 2)) || [[ $status == exited || $status == dead ]]; then bad+=" ${name#/}"
      elif [[ $status != running || $health == starting || $health == unhealthy ]]; then pend+=" ${name#/}"
      elif ((restarts > ${base[$id]})); then pend+=" ${name#/}"; base[$id]=$restarts; fi
    done
    [[ -n $bad ]] && { err "Se cae al arrancar:$bad"; return 1; }
    # Tres lecturas buenas seguidas: un contenedor sin healthcheck puede caer al momento
    if [[ -z $pend ]]; then stable=$((stable + 1)); ((stable >= 3)) && return 0; else stable=0; fi
    ((SECONDS - start > limit)) && { err "Sin terminar de arrancar tras ${limit}s:$pend"; return 1; }
    sleep 2
  done
}

deploy_stack() {
  local s=$1 args=(up -d --quiet-pull)
  title "$s — ${DESC[$s]}"
  inspect_stack "$s" # otra vez: un stack anterior pudo ocupar un puerto
  if [[ -n ${BLOCK[$s]} ]]; then while IFS= read -r l; do [[ -n $l ]] && err "$l"; done <<<"${BLOCK[$s]}"; return 1; fi
  setup_env "$s" || return 1
  [[ $s == serverbox-monitor ]] && { setup_serverbox || return 1; }
  setup_override "$s"
  setup_binds "$s" || return 1
  # La imagen de Mosquitto corrige el dueño de data/ pero no el de log/
  if [[ $s == homeassistant && $(stat -c %u homeassistant/mosquitto/log) != 1883 ]]; then
    compose "$s" run --rm --no-deps -T --entrypoint chown mosquitto -R 1883:1883 /mosquitto/log >/dev/null 2>&1 ||
      warn "No pude ajustar homeassistant/mosquitto/log: Mosquitto funcionará sin archivo de log."
  fi
  grep -qE '^[[:space:]]+build:' "$s/docker-compose.yml" && args+=(--build)
  echo "  Descargando y arrancando (la primera vez puede tardar)…"
  local log; log=$(mktemp) && TMPFILES+=("$log")
  if ! compose "$s" "${args[@]}" >"$log" 2>&1; then
    err "docker compose falló:"; tail -15 "$log" | sed 's/^/      /' >&2; return 1
  fi
  if ! wait_healthy "$s"; then
    compose "$s" logs --no-color --tail 15 2>&1 | sed 's/^/      /' >&2
    err "Más detalles: cd $s && docker compose logs"; return 1
  fi
  ok "En marcha"
}

# --- Pantallas ---------------------------------------------------------------
show_table() {
  local i=0 s
  title "Servicios"
  for s in "${STACKS[@]}"; do
    i=$((i + 1)); inspect_stack "$s"
    printf '  %2d) %-18s %-48s %s\n' "$i" "$s" "${DESC[$s]}" "$(state_label "${STATE[$s]}")"
  done
}

choose() { # rellena SEL
  local a t i bad
  while :; do
    printf '\n  Elige por número o nombre (ej.: %s1 3 5-7%s), %stodos%s, o Enter para salir.\n' "$B" "$N" "$B" "$N"
    read -r -p "  > " a || { echo; exit 130; }
    [[ -z $a ]] && exit 0
    SEL=() bad=''
    for t in ${a//,/ }; do
      if [[ $t == todos || $t == all ]]; then SEL+=("${STACKS[@]}")
      elif [[ $t =~ ^([0-9]{1,2})(-([0-9]{1,2}))?$ ]]; then
        local from=$((10#${BASH_REMATCH[1]})) to; to=$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))
        if ((from < 1 || to > ${#STACKS[@]} || from > to)); then bad+=" $t"; else for ((i = from; i <= to; i++)); do SEL+=("${STACKS[i - 1]}"); done; fi
      elif known "$t"; then SEL+=("$t"); else bad+=" $t"; fi
    done
    [[ -z $bad ]] && ((${#SEL[@]})) && return 0
    err "No entiendo:$bad"
  done
}

order_selection() { # sin repetidos y en el orden del catálogo
  local s x out=()
  for s in "${STACKS[@]}"; do for x in "${SEL[@]}"; do [[ $x == "$s" ]] && { out+=("$s"); break; }; done; done
  SEL=("${out[@]}")
}

report() { # diagnóstico de la selección; devuelve 1 si hay algo bloqueado
  local s l rc=0 foreign=0
  GOOD=()
  title "Comprobación"
  for s in "${SEL[@]}"; do
    inspect_stack "$s"
    if [[ -n ${BLOCK[$s]} ]]; then
      rc=1; err "$s: no se puede desplegar" 2>&1 # a stdout, para que no se desordene
      while IFS= read -r l; do [[ -n $l ]] && printf '      %s\n' "$l"; done <<<"${BLOCK[$s]}"
      [[ ${STATE[$s]} == ajeno ]] && foreign=1
    else GOOD+=("$s"); ok "$s$([[ ${STATE[$s]} == nuevo ]] || echo " (ya desplegado aquí: se aplica la configuración actual)")"; fi
    while IFS= read -r l; do [[ -n $l ]] && printf '      %s%s%s\n' "$Y" "$l" "$N"; done <<<"${NOTICE[$s]}"
  done
  ((foreign)) && warn "Los que son de otra carpeta se administran desde allí. Para pasarlos a esta, copia antes sus datos y su .env, y haz «docker compose down» en la carpeta original."
  if [[ " ${GOOD[*]-} " == *" adminer "* && " ${GOOD[*]-} " != *" mariadb "* ]] && ! docker container inspect mariadb >/dev/null 2>&1; then
    warn "adminer sin mariadb: funcionará, pero no habrá base de datos a la que conectarse."
  fi
  return $rc
}

usage() {
  cat <<EOF
Despliegue interactivo del homelab.

  ./deploy.sh                    menú: eliges servicios y te pregunta lo necesario
  ./deploy.sh mariadb adminer    despliega solo esos
  ./deploy.sh --all              todos
  ./deploy.sh --check [stack…]   solo comprueba conflictos, no cambia nada
  ./deploy.sh --status           estado de cada servicio
  ./deploy.sh --firewall         propone y aplica el firewall (ufw, pide sudo)

  -y, --yes    sin preguntas: usa los valores propuestos y genera las contraseñas
  -h, --help   esta ayuda

Servicios: ${STACKS[*]}
EOF
}

# shellcheck disable=SC2059 # las URL del catálogo son plantillas de printf
main() {
  local mode=deploy a s fail=0 ip
  SEL=() GOOD=()
  while (($#)); do
    case $1 in
      -h | --help) usage; exit 0 ;;
      -y | --yes) YES=1 ;;
      --all) SEL=("${STACKS[@]}") ;;
      --check) mode=check ;;
      --status) mode=status ;;
      --firewall) mode=firewall FW_ONLY=1 ;;
      -*) usage >&2; die "Opción desconocida: $1" ;;
      *) a=${1%/}; known "$a" || die "Servicio desconocido: $a (usa --help para ver la lista)"; SEL+=("$a") ;;
    esac
    shift
  done
  preflight
  if [[ $mode == status ]]; then show_table; exit 0; fi
  if [[ $mode == firewall ]]; then
    [[ -t 0 ]] || die "Hace falta una terminal: te pediré confirmación y la contraseña de sudo."
    setup_firewall; exit $?
  fi
  if [[ $mode == check ]]; then
    ((${#SEL[@]})) || SEL=("${STACKS[@]}")
    order_selection; report; exit $?
  fi
  if ((${#SEL[@]} == 0)); then
    ((YES)) && die "Con --yes indica qué servicios desplegar, o --all."
    [[ -t 0 ]] || die "El menú necesita una terminal. Sin ella: ./deploy.sh --yes <servicios>"
    show_table; choose
  fi
  ((YES)) || [[ -t 0 ]] || die "Hace falta una terminal para las preguntas, o usa --yes."
  order_selection
  report || fail=1
  ((${#GOOD[@]})) || die "No queda nada que desplegar."
  echo
  confirm "¿Desplegar ahora: ${GOOD[*]}?" || exit 0
  setup_networks "${GOOD[@]}" || exit 1
  for s in "${GOOD[@]}"; do
    if deploy_stack "$s"; then RESULT[$s]=ok; else RESULT[$s]=error; fail=1; fi
  done

  title "Resumen"
  ip=$(lan_ip)
  for s in "${SEL[@]}"; do
    case ${RESULT[$s]:-omitido} in
      ok) ok "$(printf '%-18s ' "$s")$(printf "${URL[$s]}" "$ip")"
          [[ -n ${NOTE[$s]:-} ]] && printf '      %s%s%s\n' "$D" "${NOTE[$s]}" "$N" ;;
      error) err "$(printf '%-18s ' "$s")falló (detalles arriba). Corrígelo y ejecuta: ./deploy.sh $s" ;;
      *) warn "$(printf '%-18s ' "$s")omitido por conflictos" ;;
    esac
  done
  # Al final, para que primero veas qué ha quedado en marcha
  if ufw_enabled && sudo -n grep -qsF "$FW_MARK" "$FW_RULES" 2>/dev/null; then :
  elif ((${#GOOD[@]})); then setup_firewall || fail=1; fi
  echo
  exit $fail
}
# uninstall.sh carga este archivo para reutilizar el catálogo y las utilidades
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
