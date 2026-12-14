#!/usr/bin/env bash
#
# 04-clean-gdrive.sh — удаляет архивы Takeout из Google Диска.
#
# Запускай ТОЛЬКО после того, как убедился, что архивы уже на Яндексе
# (или что содержимое уже распаковано и залито). Скрипт ничего не делает
# без явного подтверждения.
#
# Перед удалением скрипт сверяет содержимое с журналом переноса:
#   ~/.takeout-done   — архивы, которые уже распакованы и залиты
#   ~/.takeout-loose  — одиночные .MOV/.wav, которые уже скопированы
# Если хоть один архив или файл не отмечен, удаление запрещается.
#
# Использование:
#   bash 04-clean-gdrive.sh              # сверка, размер, подтверждение словом УДАЛИТЬ
#   bash 04-clean-gdrive.sh --dry-run    # только показать, ничего не удалять
#   bash 04-clean-gdrive.sh --yes        # без вопроса (для автоматизации, осознанно)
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
DONE="${DONE:-$HOME/.takeout-done}"      # архивы, уже распакованные и залитые
LOOSE="${LOOSE:-$HOME/.takeout-loose}"   # одиночные .MOV/.wav, уже скопированные

YES=0
DRY=0

usage() {
  awk 'NR==1 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "$0"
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

# ---------- сверка с журналом переноса ----------
# Удаление необратимо: в Google лежат оригиналы. Поэтому сначала сверяем
# список с тем, что скрипт уже обработал. Ошибка тут стоит дороже, чем
# лишний запуск действия 2/4/5.
log "=== сверка с журналом переноса"

[ -f "$DONE" ]  || die "нет $DONE — ни один архив ещё не обработан, удалять нечего"
[ -f "$LOOSE" ] || : > "$LOOSE"

archives=$(rclone lsf "$SRC" --files-only 2>/dev/null | grep -Ei '\.(zip|tgz|tar\.gz)$' | sort)
loose=$(rclone lsf "$SRC" --files-only 2>/dev/null | grep -Ei '\.(mov|wav)$' | sort)

total=0
[ -n "$archives" ] && total=$(printf '%s\n' "$archives" | wc -l | tr -d ' ')

missing=$(printf '%s\n' "$archives" | grep -vxF -f "$DONE" 2>/dev/null || true)
missing_loose=$(printf '%s\n' "$loose" | grep -vxF -f "$LOOSE" 2>/dev/null || true)

if [ -n "$missing" ]; then
  n=$(printf '%s\n' "$missing" | wc -l | tr -d ' ')
  log "!! перенесено не всё: $n из $total архивов нет в $DONE"
  printf '%s\n' "$missing" | head -10 | sed 's/^/   - /'
  [ "$n" -gt 10 ] && log "   ... и ещё $((n - 10))"
  log "   удаление запрещено: сначала доделай действия 2/4/5"
  exit 1
fi
if [ -n "$missing_loose" ]; then
  n=$(printf '%s\n' "$missing_loose" | wc -l | tr -d ' ')
  log "!! одиночные файлы не скопированы: $n"
  printf '%s\n' "$missing_loose" | head -10 | sed 's/^/   - /'
  log "   удаление запрещено: сначала доделай действие 2/4/5"
  exit 1
fi
log "   всё сходится: архивов $total, все отмечены как готовые"

if [ "$DRY" -eq 1 ]; then
  log "это пробный прогон (--dry-run). Ничего не удалено."
  exit 0
fi

if [ "$YES" -eq 1 ]; then
  log "!! --yes: подтверждение пропущено. Удаление необратимо."
else
  if [ ! -t 0 ]; then
    die "нет терминала для подтверждения — запусти с --yes (только осознанно)"
  fi
  cat <<WARN

############################################################
#  СТОП. ЭТО ОРИГИНАЛЫ ВАШИХ ФАЙЛОВ
#
#  Из $SRC будут удалены архивы Google Takeout — то, что Google
#  собрал из вашего аккаунта. Восстановить их будет НЕЧЕМ.
#
#  Сверка выше говорит, что скрипт их обработал, но это не значит,
#  что копии целы. Открой Яндекс и убедись сам:
#    1) фото и документы открываются;
#    2) одиночные .MOV/.wav на месте;
#    3) объём на Диске похож на ожидаемый.
############################################################
WARN
  printf '\nВы точно сделали копии и проверили их? [y/N] '
  read -r ans
  case "$ans" in
    y|Y|yes|YES) ;;
    *) log "отмена"; exit 1 ;;
  esac

  printf 'Чтобы удалить безвозвратно, напиши слово УДАЛИТЬ: '
  read -r word
  case "$word" in
    УДАЛИТЬ|удалить|DELETE|delete) ;;
    *) log "отмена: введено не УДАЛИТЬ"; exit 1 ;;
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
