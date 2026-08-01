#!/usr/bin/env bash
#
# os-upgrade.sh
# Upgrade automático de Debian (bookworm -> trixie, etc.) o Ubuntu
# (a la siguiente release / última LTS) pensado para correr dentro
# de un contenedor (CT) de Proxmox.
#
# Uso remoto (subiendo esto a GitHub, raw URL):
#   curl -fsSL https://raw.githubusercontent.com/<user>/<repo>/main/os-upgrade.sh | bash
#
# Uso local:
#   chmod +x os-upgrade.sh && sudo ./os-upgrade.sh
#
# Al arrancar te pregunta el modo: verbose, no verbose o cancelar.
# Para saltarte esa pregunta (p. ej. en el curl | bash automático), define
# VERBOSE=1 o VERBOSE=0 como variable de entorno antes de lanzarlo.
#
# Variables de entorno opcionales:
#   VERBOSE=0/1          -> salta el menú inicial: 1 = verbose, 0 = no verbose
#   AUTO_REBOOT=1        -> reinicia automáticamente al terminar (por defecto 0)
#   ASSUME_YES=1         -> no pide confirmación antes de empezar (por defecto 0)
#   SKIP_BACKUP=0/1       -> desactiva el backup de /etc/apt (por defecto 0, o sea SÍ hace backup)
#
set -euo pipefail

LOG_FILE="/var/log/os-upgrade-$(date +%Y%m%d-%H%M%S).log"

AUTO_REBOOT="${AUTO_REBOOT:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
SKIP_BACKUP="${SKIP_BACKUP:-0}"
VERBOSE="${VERBOSE:-}"

# fd 3 = terminal real. La usamos para que los mensajes de progreso (c_green,
# c_yellow, c_red, prompts) se vean SIEMPRE en pantalla, incluso en modo no
# verbose donde el output crudo de apt/dpkg solo va al log.
exec 3>&1

# ---------- menú inicial: verbose / no verbose / cancelar ----------
choose_mode() {
  if [[ "$VERBOSE" == "0" || "$VERBOSE" == "1" ]]; then
    return 0
  fi
  {
    echo ""
    echo "¿Cómo quieres ejecutar el upgrade?"
    echo "  1) Verbose     - ver en pantalla todo el output de apt/dpkg"
    echo "  2) No verbose  - solo mensajes de progreso (el detalle completo queda en el log)"
    echo "  3) Cancelar"
  } >&3
  local choice
  read -r -p "Opción [1/2/3]: " choice
  case "$choice" in
    1) VERBOSE=1 ;;
    2) VERBOSE=0 ;;
    *) echo "Cancelado por el usuario." >&3; exit 0 ;;
  esac
}

choose_mode

# Según el modo elegido: en verbose, todo (apt/dpkg incluido) va a pantalla
# Y al log. En no verbose, todo va SOLO al log; los mensajes de progreso
# igualmente se verán porque usan fd 3 (ver log_msg más abajo).
if [[ "$VERBOSE" == "1" ]]; then
  exec > >(tee -a "$LOG_FILE") 2>&1
else
  exec >> "$LOG_FILE" 2>&1
fi

c_yellow_early() { printf '\033[33m%s\033[0m\n' "$*" >&3; }
c_yellow_early "Modo: $([ "$VERBOSE" == "1" ] && echo verbose || echo 'no verbose (silencioso)')"
c_yellow_early "Log completo en: $LOG_FILE"

# Siempre en modo no interactivo: sin esto, debconf puede intentar preguntar
# algo y quedarse colgado cuando el script corre vía 'curl | bash' (sin TTY).
export DEBIAN_FRONTEND=noninteractive
export DEBIAN_PRIORITY=critical

# Opciones de dpkg para conffiles modificados: usa la acción por defecto y,
# si hay conflicto, conserva la versión que ya tenías (la más segura para
# no perder configuración local, p.ej. /etc/crontab, /etc/ssh/sshd_config).
# Sin esto, dpkg pregunta interactivamente y, sin TTY, aborta con
# "end of file on stdin at conffile prompt" dejando paquetes a medio configurar.
DPKG_CONFFILE_OPTS=(-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

# Wrapper para todas las llamadas a apt-get: fuerza no interactivo, aplica
# las opciones de conffiles anteriores, y desconecta stdin de /dev/null para
# que nada quede esperando entrada aunque algo se escape a los controles previos.
apt_get() {
  apt-get "${DPKG_CONFFILE_OPTS[@]}" -y "$@" < /dev/null
}

# ---------- utilidades ----------
# Los mensajes de progreso se escriben al log (fd 1, que ya está redirigido
# arriba) Y también a la terminal real (fd 3), para que se vean siempre,
# aunque estemos en modo no verbose.
log_msg() { printf '%b\n' "$*"; printf '%b\n' "$*" >&3; }
c_red()   { log_msg "\033[31m$*\033[0m"; }
c_green() { log_msg "\033[32m$*\033[0m"; }
c_yellow(){ log_msg "\033[33m$*\033[0m"; }
die()     { c_red "ERROR: $*"; exit 1; }

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "Este script debe ejecutarse como root (dentro del CT: root por defecto, o usa sudo)."
  fi
}

confirm() {
  local prompt="$1"
  if [[ "$ASSUME_YES" == "1" ]]; then
    return 0
  fi
  printf '%s [s/N]: ' "$prompt" >&3
  local ans
  read -r ans
  [[ "$ans" =~ ^[sSyY]$ ]]
}

check_lxc() {
  if [[ -f /run/systemd/container ]] || grep -qa container=lxc /proc/1/environ 2>/dev/null; then
    c_yellow "Detectado entorno de contenedor (LXC/Proxmox). Aplico ajustes específicos."
  fi
}

# Repara cualquier paquete que haya quedado a medio configurar de una
# ejecución anterior antes de seguir (idempotente si no hay nada roto).
fix_broken_state() {
  dpkg --configure -a "${DPKG_CONFFILE_OPTS[@]}" < /dev/null || true
  apt_get -f install || true
}

backup_apt() {
  [[ "$SKIP_BACKUP" == "1" ]] && return 0
  local ts
  ts="$(date +%Y%m%d-%H%M%S)"
  local bak="/root/apt-backup-${ts}"
  mkdir -p "$bak"
  cp -a /etc/apt/sources.list "$bak/" 2>/dev/null || true
  cp -a /etc/apt/sources.list.d "$bak/" 2>/dev/null || true
  c_green "Backup de configuración de APT guardado en: $bak"
}

apt_cleanup() {
  apt_get autoremove --purge || true
  apt_get autoclean || true
}

# ---------- Debian ----------
# Tabla de respaldo por si 'distro-info' no está disponible (sin red, etc.)
debian_next_codename_fallback() {
  case "$1" in
    buster)   echo "bullseye" ;;
    bullseye) echo "bookworm" ;;
    bookworm) echo "trixie" ;;
    trixie)   echo "forky" ;;
    *) echo "" ;;
  esac
}

# Determina la siguiente release de Debian de forma dinámica usando el
# paquete 'distro-info', que Debian mantiene actualizado vía APT. Así el
# script no necesita editarse cada vez que sale una versión nueva.
debian_next_codename() {
  local current="$1"
  local next=""

  if ! command -v debian-distro-info >/dev/null 2>&1; then
    apt_get install distro-info >/dev/null 2>&1 || true
  fi

  if command -v debian-distro-info >/dev/null 2>&1; then
    # Lista todas las series conocidas, en orden cronológico (antigua -> nueva)
    local series
    series="$(debian-distro-info --all 2>/dev/null || true)"
    if [[ -n "$series" ]]; then
      next="$(awk -v cur="$current" '
        $0 == cur { found=1; next }
        found { print; exit }
      ' <<< "$series")"
    fi
  fi

  if [[ -z "$next" ]]; then
    c_yellow "No pude usar 'distro-info' para detectar la siguiente versión, uso tabla interna de respaldo."
    next="$(debian_next_codename_fallback "$current")"
  fi

  echo "$next"
}

upgrade_debian() {
  local current next
  current="$(. /etc/os-release && echo "$VERSION_CODENAME")"
  [[ -z "$current" ]] && die "No pude detectar el codename de Debian actual."

  next="$(debian_next_codename "$current")"
  [[ -z "$next" ]] && die "No sé a qué versión saltar después de '$current'. Actualiza el script o hazlo manualmente."
  if [[ "$next" == "sid" ]]; then
    die "'$current' es actualmente la última versión estable de Debian; todavía no hay una nueva release publicada a la que saltar."
  fi

  c_green "Debian detectado: $current -> voy a subir a: $next"
  confirm "¿Continuar con el upgrade $current -> $next?" || die "Cancelado por el usuario."

  backup_apt
  fix_broken_state

  c_yellow "[1/6] Actualizando paquetes en la versión actual ($current)..."
  apt_get update
  apt_get upgrade
  apt_get full-upgrade
  apt_cleanup

  c_yellow "[2/6] Cambiando las fuentes de APT de '$current' a '$next'..."
  # Reemplaza el codename en sources.list y en sources.list.d/*.list
  sed -i "s/\b${current}\b/${next}/g" /etc/apt/sources.list || true
  if [[ -d /etc/apt/sources.list.d ]]; then
    find /etc/apt/sources.list.d -maxdepth 1 -type f \( -name '*.list' -o -name '*.sources' \) -print0 \
      | xargs -0 -r sed -i "s/\b${current}\b/${next}/g"
  fi

  c_yellow "[3/6] Actualizando índices de paquetes ($next)..."
  apt_get update

  c_yellow "[4/6] Upgrade mínimo sin paquetes nuevos..."
  apt_get upgrade --without-new-pkgs

  c_yellow "[5/6] Full-upgrade (dist-upgrade) a $next..."
  apt_get full-upgrade

  c_yellow "[6/6] Limpieza final..."
  apt_cleanup

  c_green "Upgrade de Debian $current -> $next completado."
  local new_codename
  new_codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"
  c_green "Codename actual tras el upgrade: $new_codename"

  if [[ "$new_codename" != "$next" ]]; then
    c_yellow "Aviso: el codename reportado no coincide con el esperado. Revisa manualmente con 'cat /etc/os-release'."
  fi

  post_upgrade_notes
}

# ---------- Ubuntu ----------
upgrade_ubuntu() {
  c_green "Ubuntu detectado. Se usará el mecanismo oficial 'do-release-upgrade'."
  confirm "¿Continuar con la actualización de Ubuntu a la siguiente versión disponible?" || die "Cancelado por el usuario."

  backup_apt
  fix_broken_state

  c_yellow "[1/4] Actualizando paquetes actuales..."
  apt_get update
  apt_get upgrade
  apt_cleanup

  c_yellow "[2/4] Instalando herramienta de actualización de release..."
  apt_get install ubuntu-release-upgrader-core

  c_yellow "[3/4] Lanzando do-release-upgrade..."
  # -f DistUpgradeViewNonInteractive evita prompts, pero en contenedores puede
  # requerir 'script -qec' para simular un TTY. Se intenta primero en modo normal.
  if command -v script >/dev/null 2>&1; then
    script -qec "do-release-upgrade -f DistUpgradeViewNonInteractive" /dev/null || {
      c_yellow "do-release-upgrade falló en modo no interactivo, reintentando en modo normal (puede pedir confirmación)..."
      do-release-upgrade
    }
  else
    do-release-upgrade
  fi

  c_yellow "[4/4] Limpieza final..."
  apt_cleanup

  c_green "Upgrade de Ubuntu completado."
  post_upgrade_notes
}

post_upgrade_notes() {
  cat <<'EOF'

============================================================
 Upgrade finalizado. Recomendaciones:
 - Revisa /etc/apt/sources.list y sources.list.d por si quedó
   algún repo de terceros con el codename antiguo.
 - Revisa servicios críticos (nginx, docker, bases de datos, etc.)
 - Si el kernel se actualizó (fuera de un CT, en una VM/host),
   es necesario reiniciar para aplicar el nuevo kernel.
============================================================
EOF

  if [[ "$AUTO_REBOOT" == "1" ]]; then
    c_yellow "AUTO_REBOOT=1 -> reiniciando en 10 segundos..."
    sleep 10
    reboot
  else
    c_yellow "No se reinició automáticamente. Ejecuta 'reboot' cuando quieras aplicar todos los cambios."
  fi
}

main() {
  need_root
  check_lxc

  [[ -r /etc/os-release ]] || die "No se encontró /etc/os-release, no puedo detectar el sistema."
  local id
  id="$(. /etc/os-release && echo "$ID")"

  c_green "Log de esta ejecución: $LOG_FILE"

  case "$id" in
    debian) upgrade_debian ;;
    ubuntu) upgrade_ubuntu ;;
    *) die "Sistema no soportado: '$id'. Este script solo soporta Debian y Ubuntu." ;;
  esac
}

main "$@"
