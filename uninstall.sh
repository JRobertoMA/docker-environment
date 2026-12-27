#!/usr/bin/env bash
# Desinstalación interactiva del homelab. Uso: ./uninstall.sh --help
#
# Principios:
#  - Solo toca contenedores creados desde esta carpeta (etiqueta de Compose).
#  - Por defecto conserva configuración y datos. Borrarlos es una opción aparte,
#    con la lista de lo que se borra y confirmación escribiendo el nombre.
#  - Nunca borra nada fuera de la carpeta del servicio (bibliotecas, descargas,
#    discos externos), ni los proyectos de php-apache/htdocs ni las copias de
#    seguridad.
set -uo pipefail
# shellcheck source=deploy.sh
source "$(dirname "${BASH_SOURCE[0]}")/deploy.sh" || exit 1
trap 'echo; err "Cancelado. Lo ya desinstalado no se recupera; el resto sigue como estaba."; exit 130' INT TERM

LABEL_DIR=com.docker.compose.project.working_dir
LABEL_PRJ=com.docker.compose.project
# Se conservan aunque se borre todo: código propio y copias de seguridad
KEEP_PATHS=(php-apache/htdocs mariadb/backups crafty-4/backups)
# Avisos especiales al borrar datos
declare -A DATA_NOTE=(
  [immich-app]="con library/ se van tus fotos y vídeos si UPLOAD_LOCATION apunta dentro de la carpeta"
  [mariadb]="todas las bases de datos; las copias de mariadb/backups/ se conservan"
  [crafty-4]="los mundos de Minecraft; las copias de crafty-4/backups/ se conservan"
  [homeassistant]="la configuración hecha desde la web, integraciones e historial"
)
HELPER=busybox:stable   # borra como root lo que crearon los contenedores
PULLED=0
LEVEL=remove            # stop | remove | images | purge
declare -A ACTION           # nivel efectivo por servicio (purge puede bajar a images)
declare -A DATA         # rutas a borrar por servicio (relativas al servicio)

own_containers() { docker ps -aq --filter "label=$LABEL_DIR=$ROOT/$1"; }
level_text() {
  case $1 in
    stop) echo "detener" ;; remove) echo "quitar contenedores" ;; skip) echo "sin cambios" ;;
    images) echo "quitar contenedores e imágenes" ;; purge) echo "borrar todo" ;;
  esac
}

# Lo que deploy.sh o los contenedores generaron dentro de la carpeta del servicio:
# lo que git no versiona, menos lo protegido.
data_paths() { # stack -> rutas relativas al stack, una por línea
  local s=$1 p k keep
  git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 || return 1
  while IFS= read -r -d '' p; do
    keep=0
    for k in "${KEEP_PATHS[@]}"; do [[ $p == "$k" || $p == "$k"/* ]] && keep=1; done
    ((keep)) || printf '%s\n' "${p#"$s"/}"
  done < <(git -C "$ROOT" ls-files -z --others --ignored --exclude-standard --directory -- "$s/")
}

outside_mounts() { # carpetas del host montadas por el servicio fuera de su carpeta
  local ids
  mapfile -t ids < <(own_containers "$1")
  ((${#ids[@]})) || return 0
  docker inspect -f '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}{{"\n"}}{{end}}{{end}}' "${ids[@]}" |
    grep -vE "^($ROOT/$1(/|$)|/(etc|dev|proc|sys|run|var/run|usr|lib|boot|tmp)(/|$))" | grep . | sort -u
}

ensure_helper() { # fuera de subshells, para recordar si hay que borrarla al final
  docker image inspect "$HELPER" >/dev/null 2>&1 && return 0
  docker pull -q "$HELPER" >/dev/null || { err "No pude descargar $HELPER"; return 1; }
  PULLED=1
}
helper() { # helper stack comando... : ejecuta en un contenedor con la carpeta del servicio en /w
  local s=$1; shift
  docker run --rm --network none -v "$ROOT/$s:/w" -w /w "$HELPER" "$@"
}

choose_level() {
  local a
  title "¿Qué hago con ellos?"
  printf '   1) Detener: se paran y ./deploy.sh los vuelve a arrancar tal cual\n'
  printf '   2) Quitar los contenedores: conserva configuración, datos y .env %s(por defecto)%s\n' "$D" "$N"
  printf '   3) Quitar contenedores e imágenes: además libera el disco de las imágenes\n'
  printf '   4) Borrar todo: además borra configuración, datos y .env de la carpeta del servicio\n'
  while :; do
    read -r -p "  Opción [2]: " a || { echo; exit 130; }
    case ${a:-2} in
      1) LEVEL=stop; return ;; 2) LEVEL=remove; return ;;
      3) LEVEL=images; return ;; 4) LEVEL=purge; return ;;
    esac
  done
}

# Muestra qué se borraría y pide escribir el nombre; sin confirmar, conserva los datos
confirm_purge() {
  local s=$1 p sz sizes ext answer paths=()
  if ! git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    warn "$s: esta carpeta no es un clon de git y no sé distinguir tus datos de los archivos del repositorio. Conservo los datos."
    keep_data "$s"; return
  fi
  mapfile -t paths < <(data_paths "$s")
  ext=$(outside_mounts "$s")
  if ((${#paths[@]} == 0)); then DATA[$s]=''; return; fi
  printf '\n  %s%s%s: se borrará\n' "$B" "$s" "$N"
  [[ -n ${DATA_NOTE[$s]:-} ]] && printf '  %s%s%s\n' "$Y" "${DATA_NOTE[$s]}" "$N"
  sizes=$(helper "$s" du -sh -- "${paths[@]}" 2>/dev/null) || sizes=$(printf '?\t%s\n' "${paths[@]}")
  while IFS=$'\t' read -r sz p; do printf '    %6s  %s/%s\n' "$sz" "$s" "${p#./}"; done <<<"$sizes"
  if [[ -n $ext ]]; then
    printf '  %sSe conservan (fuera de la carpeta):%s\n' "$G" "$N"
    while IFS= read -r p; do printf '            %s\n' "$p"; done <<<"$ext"
  fi
  DATA[$s]=$(printf '%s\n' "${paths[@]}")
  ((YES)) && return
  read -r -p "  Escribe «$s» para borrarlo (Enter = conservar los datos): " answer || { echo; exit 130; }
  [[ $answer == "$s" ]] || { ok "Conservo los datos de $s"; keep_data "$s"; }
}
keep_data() { # al no borrar datos: imágenes fuera si hay contenedores; si no, nada que hacer
  DATA[$1]=''
  if [[ -n $(own_containers "$1") ]]; then ACTION[$1]=images; else ACTION[$1]=skip; fi
}

remove_images() { # imágenes que ya no usa ningún contenedor
  local img tags
  for img in "$@"; do
    [[ -n $(docker ps -aq --filter "ancestor=$img") ]] && continue
    tags=$(docker image inspect -f '{{join .RepoTags " "}}' "$img" 2>/dev/null) || continue
    # shellcheck disable=SC2086 # varias etiquetas separadas por espacios
    docker image rm ${tags:-$img} >/dev/null 2>&1 || docker image rm "$img" >/dev/null 2>&1 || true
  done
}

uninstall_stack() {
  local s=$1 lvl=${ACTION[$1]} ids imgs=() prjs=() p x paths=()
  [[ $lvl == skip ]] && return 0
  title "$s — $(level_text "$lvl")"
  mapfile -t ids < <(own_containers "$s")
  if ((${#ids[@]})); then
    mapfile -t imgs < <(docker inspect -f '{{.Image}}' "${ids[@]}" | sort -u)
    mapfile -t prjs < <(docker inspect -f "{{index .Config.Labels \"$LABEL_PRJ\"}}" "${ids[@]}" | sort -u)
    docker stop -t 60 "${ids[@]}" >/dev/null || { err "No pude detener $s"; return 1; }
    ok "Detenido"
    [[ $lvl == stop ]] && return 0
    # -v: también sus volúmenes anónimos, que ningún contenedor nuevo reutilizaría
    docker rm -v "${ids[@]}" >/dev/null || { err "No pude quitar los contenedores de $s"; return 1; }
    for p in "${prjs[@]}"; do
      for x in $(docker network ls -q --filter "label=$LABEL_PRJ=$p"); do docker network rm "$x" >/dev/null 2>&1; done
    done
    ok "Contenedores quitados"
  elif [[ $lvl == stop || $lvl == remove ]]; then
    ok "No tenía contenedores"; return 0
  fi
  if [[ $lvl == purge ]]; then
    for p in "${prjs[@]}"; do
      for x in $(docker volume ls -q --filter "label=$LABEL_PRJ=$p"); do docker volume rm "$x" >/dev/null || warn "No pude borrar el volumen $x"; done
    done
    mapfile -t paths < <(grep . <<<"${DATA[$s]:-}")
    if ((${#paths[@]})); then
      helper "$s" rm -rf -- "${paths[@]}" || { err "No pude borrar los datos de $s"; return 1; }
      ok "Datos borrados: la carpeta queda como recién clonada"
    fi
  fi
  if [[ $lvl == images || $lvl == purge ]] && ((${#imgs[@]})); then
    remove_images "${imgs[@]}"; ok "Imágenes quitadas (las que ya no usa ningún otro contenedor)"
  fi
  return 0
}

shared_networks_cleanup() {
  local n busy=0 left=()
  for n in infra_net media_net dev_net monitor_net; do
    docker network inspect "$n" >/dev/null 2>&1 || continue
    left+=("$n")
    [[ $(docker network inspect -f '{{len .Containers}}' "$n") == 0 ]] || busy=1
  done
  ((${#left[@]} && !busy)) || return 0
  ((YES)) && return 0
  echo
  confirm "Ningún contenedor usa ya las redes compartidas (${left[*]}). ¿Las borro?" n || return 0
  docker network rm "${left[@]}" >/dev/null && ok "Redes compartidas borradas"
}

usage() {
  cat <<EOF
Desinstalación interactiva del homelab.

  ./uninstall.sh                  menú: eliges servicios y qué hacer con ellos
  ./uninstall.sh adminer jellyfin solo esos
  ./uninstall.sh --all            todos los desplegados desde esta carpeta

  --stop       solo detenerlos
  --images     quitar contenedores e imágenes
  --purge      borrar todo, también configuración, datos y .env de la carpeta
  -y, --yes    sin preguntas (sin --stop, --images o --purge: quitar contenedores)
  -h, --help   esta ayuda

Por defecto se quitan los contenedores y se conservan configuración y datos:
./deploy.sh los vuelve a crear tal cual. Nunca se borra lo que está fuera de la
carpeta del servicio, ni ${KEEP_PATHS[*]}.

Servicios: ${STACKS[*]}
EOF
}

main_uninstall() {
  local a s fail=0 i todo=() lvl_set=0 idle=()
  SEL=()
  while (($#)); do
    case $1 in
      -h | --help) usage; exit 0 ;;
      -y | --yes) YES=1 ;;
      --all) SEL=("${STACKS[@]}") ;;
      --stop) LEVEL=stop lvl_set=1 ;;
      --images) LEVEL=images lvl_set=1 ;;
      --purge) LEVEL=purge lvl_set=1 ;;
      -*) usage >&2; die "Opción desconocida: $1" ;;
      *) a=${1%/}; known "$a" || die "Servicio desconocido: $a (usa --help para ver la lista)"; SEL+=("$a") ;;
    esac
    shift
  done
  command -v docker >/dev/null || die "Docker no está instalado."
  docker info >/dev/null 2>&1 || die "No tengo acceso a Docker (¿estás en el grupo docker?)."
  ((YES)) || [[ -t 0 ]] || die "Hace falta una terminal para las preguntas, o usa --yes."
  if ((${#SEL[@]} == 0)); then
    ((YES)) && die "Con --yes indica qué servicios, o --all."
    show_table; choose
  fi
  order_selection

  # Solo lo desplegado desde aquí (o, al borrar todo, lo que dejó datos)
  title "Comprobación"
  for s in "${SEL[@]}"; do
    inspect_stack "$s"
    if [[ ${STATE[$s]} == ajeno ]]; then
      warn "$s: sus contenedores son de otra carpeta, no los toco."
    elif [[ ${STATE[$s]} != nuevo ]]; then
      todo+=("$s"); ok "$s ($(state_label "${STATE[$s]}"))"
    elif { ((!lvl_set)) || [[ $LEVEL == purge ]]; } && [[ -n $(data_paths "$s" 2>/dev/null) ]]; then
      todo+=("$s"); ok "$s (sin contenedores, pero con datos: solo se puede borrar todo)"
    else
      idle+=("$s")
    fi
  done
  ((${#idle[@]})) && printf '  %s○ Sin desplegar: %s%s\n' "$D" "${idle[*]}" "$N"
  ((${#todo[@]})) || { echo; ok "Nada que desinstalar."; exit 0; }
  ((lvl_set || YES)) || choose_level
  # Sin borrar datos, lo que no está desplegado no tiene nada que hacer
  if [[ $LEVEL != purge ]]; then
    local t=()
    for s in "${todo[@]}"; do [[ ${STATE[$s]} == nuevo ]] || t+=("$s"); done
    todo=("${t[@]}")
    ((${#todo[@]})) || { echo; ok "Nada que desinstalar."; exit 0; }
  fi
  for s in "${todo[@]}"; do ACTION[$s]=$LEVEL; done
  if [[ $LEVEL == purge ]]; then
    ensure_helper || exit 1
    title "Datos que se borrarán"
    for s in "${todo[@]}"; do confirm_purge "$s"; done
  fi
  title "Plan"
  local plan=()
  for s in "${todo[@]}"; do
    [[ ${ACTION[$s]} == skip ]] && continue
    plan+=("$s"); printf '  %-18s %s\n' "$s" "$(level_text "${ACTION[$s]}")"
  done
  ((${#plan[@]})) || { ok "Nada que hacer."; exit 0; }
  echo
  confirm "¿Continuar?" n || exit 0

  # Al revés del orden de despliegue: primero lo que depende de otros
  for ((i = ${#todo[@]} - 1; i >= 0; i--)); do
    s=${todo[i]}
    if uninstall_stack "$s"; then RESULT[$s]=ok; else RESULT[$s]=error; fail=1; fi
  done
  shared_networks_cleanup
  ((PULLED)) && docker image rm "$HELPER" >/dev/null 2>&1
  ((PULLED)) || true

  title "Resumen"
  for s in "${todo[@]}"; do
    if [[ ${RESULT[$s]} == ok ]]; then ok "$(printf '%-18s ' "$s")$(level_text "${ACTION[$s]}")"
    else err "$(printf '%-18s ' "$s")falló (detalles arriba)"; fi
  done
  local remaining=''
  for s in "${STACKS[@]}"; do remaining+=$(own_containers "$s"); done
  if [[ -f /etc/ufw/after.rules.antes-de-deploy && -z $remaining ]]; then
    printf '\n  %sEl firewall que configuró deploy.sh sigue activo. Para deshacerlo: sudo cp /etc/ufw/after.rules.antes-de-deploy /etc/ufw/after.rules,\n  borra las reglas «deploy.sh» de sudo ufw status numbered (sudo ufw delete N),\n  ejecuta sudo ufw reload y vacía la regla de Docker con sudo iptables -F DOCKER-USER (o reinicia).%s\n' "$D" "$N"
  fi
  [[ $LEVEL == stop || $LEVEL == remove ]] && printf '\n  %sPara volver a levantarlos: ./deploy.sh %s%s\n' "$D" "${todo[*]}" "$N"
  echo
  exit $fail
}

main_uninstall "$@"
