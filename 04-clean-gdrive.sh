#!/usr/bin/env bash
#
# 04-clean-gdrive.sh — удаляет архивы Takeout из Google Диска.
#
# Запускай ТОЛЬКО после того, как убедился, что архивы уже на Яндексе
# (или что содержимое уже распаковано и залито). Скрипт ничего не делает
# без явного подтверждения.
#
# Использование:
#   bash 04-clean-gdrive.sh              # показать размер и спросить подтверждение
#   bash 04-clean-gdrive.sh --dry-run    # только показать, ничего не удалять
#   bash 04-clean-gdrive.sh --yes        # удалить без вопроса (для автоматизации)
#
# Важно: remote 'gdrive' обычно настроен read-only (scope drive.readonly).
# Для удаления нужен remote с полным доступом. Пример:
#   rclone config          # создать gdrive-rw, scope = drive (полный)
#   SRC=gdrive-rw:Takeout bash 04-clean-gdrive.sh --yes
#
# Переменные окружения:
#   SRC  что удалять (по умолчанию gdrive:Takeout)
#   LOG  файл лога (по умолчанию ~/takeout-clean.log)
#
set -uo pipefail

SRC="${SRC:-gdrive:Takeout}"
LOG="${LOG:-$HOME/takeout-clean.log}"

YES=0
DRY=0

usage() {
  sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
}

for a in "$@"; do
  case "$a" in
    --yes|-y)   YES=1 ;;
    --dry-run)  DRY=1 ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "неизвестный аргумент: $a (см. --help)" >&2; exit 2 ;;
  esac
done

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "!! $*"; exit 1; }

mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
exec > >(tee -a "$LOG") 2>&1

log "=== Oqvi TakeToYandex: очистка Google Диска"
log "удаляем: $SRC"
log "лог:      $LOG"

# ---------- проверки ----------
command -v rclone >/dev/null 2>&1 || die "rclone не установлен (см. README)"

case "$SRC" in
  *:?*) ;;
  *) die "отказ: SRC='$SRC' указывает на корень remote — так нельзя" ;;
esac

if ! rclone lsf "$SRC" --max-depth 1 >/dev/null 2>&1; then
  die "не удалось прочитать $SRC — папка существует? remote настроен?"
fi

# ---------- что удаляем ----------
log "=== содержимое $SRC"
if command -v jq >/dev/null 2>&1; then
  json=$(rclone size "$SRC" --fast-list --json 2>/dev/null || true)
  if [ -n "$json" ]; then
    count=$(printf '%s' "$json" | jq -r '.count // 0')
    bytes=$(printf '%s' "$json" | jq -r '.bytes // 0')
    log "файлов: $count"
    log "объём:  $((bytes / 1073741824)) ГиБ ($bytes байт)"
  fi
else
  rclone size "$SRC" --fast-list || true
fi

if [ "$DRY" -eq 1 ]; then
  log "это пробный прогон (--dry-run). Ничего не удалено."
  exit 0
fi

if [ "$YES" -ne 1 ]; then
  if [ ! -t 0 ]; then
    die "нет терминала для подтверждения — запусти с --yes"
  fi
  echo
  printf 'Удалить ВСЁ содержимое %s из Google Диска? [y/N] ' "$SRC"
  read -r ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) log "отмена"; exit 1 ;;
  esac
fi

# ---------- удаление ----------
log "=== удаляю $SRC"
if rclone purge "$SRC"; then
  log "готово: $SRC удалён из Google Диска"
else
  rc=$?
  log "!! rclone purge вернул код $rc"
  log "   Скорее всего remote настроен read-only (scope drive.readonly)."
  log "   Создай remote с полным доступом и повтори:"
  log "     rclone config                 # name: gdrive-rw, scope: drive"
  log "     SRC=gdrive-rw:Takeout bash 04-clean-gdrive.sh --yes"
  exit 1
fi

if rclone lsf "$SRC" --max-depth 1 >/dev/null 2>&1; then
  log "!! папка всё ещё читается — проверь результат вручную"
  exit 1
fi

log "=== готово"
