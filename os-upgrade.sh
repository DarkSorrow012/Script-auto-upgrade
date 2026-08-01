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
# Variables de entorno opcionales:
#   AUTO_REBOOT=1        -> reinicia automáticamente al terminar (por defecto 0)
#   ASSUME_YES=1         -> no pide confirmación antes de empezar (por defecto 0)
#   SKIP_BACKUP=0/1       -> desactiva el backup de /etc/apt (por defecto 0, o sea SÍ hace backup)
#
set -euo pipefail

LOG_FILE="/var/log/os-upgrade-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1

AUTO_REBOOT="${AUTO_REBOOT:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
SKIP_BACKUP="${SKIP_BACKUP:-0}"

# ---------- utilidades ----------
c_red()   { printf '\033[31m%s\033[0m\n' "$*"; }
c_green() { printf '\033[32m%s\033[0m\n' "$*"; }
c_yellow(){ printf '\033[33m%s\033[0m\n' "$*"; }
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
  read -r -p "$prompt [s/N]: " ans
  [[ "$ans" =~ ^[sSyY]$ ]]
}

check_lxc() {
  if [[ -f /run/systemd/container ]] || grep -qa container=lxc /proc/1/environ 2>/dev/null; then
    c_yellow "Detectado entorno de contenedor (LXC/Proxmox). Aplico ajustes específicos."
    export DEBIAN_FRONTEND=noninteractive
  fi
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
  apt-get autoremove --purge -y || true
  apt-get autoclean -y || true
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
    apt-get install -y distro-info >/dev/null 2>&1 || true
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

  c_yellow "[1/6] Actualizando paquetes en la versión actual ($current)..."
  apt-get update
  apt-get -y upgrade
  apt-get -y full-upgrade
  apt_cleanup

  c_yellow "[2/6] Cambiando las fuentes de APT de '$current' a '$next'..."
  # Reemplaza el codename en sources.list y en sources.list.d/*.list
  sed -i "s/\b${current}\b/${next}/g" /etc/apt/sources.list || true
  if [[ -d /etc/apt/sources.list.d ]]; then
    find /etc/apt/sources.list.d -maxdepth 1 -type f \( -name '*.list' -o -name '*.sources' \) -print0 \
      | xargs -0 -r sed -i "s/\b${current}\b/${next}/g"
  fi

  c_yellow "[3/6] Actualizando índices de paquetes ($next)..."
  apt-get update

  c_yellow "[4/6] Upgrade mínimo sin paquetes nuevos..."
  apt-get -y upgrade --without-new-pkgs

  c_yellow "[5/6] Full-upgrade (dist-upgrade) a $next..."
  apt-get -y full-upgrade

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

  c_yellow "[1/4] Actualizando paquetes actuales..."
  apt-get update
  apt-get -y upgrade
  apt_cleanup

  c_yellow "[2/4] Instalando herramienta de actualización de release..."
  apt-get install -y ubuntu-release-upgrader-core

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
