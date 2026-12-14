#!/usr/bin/env bash
#
# 01-download.sh — копирует архивы Google Takeout из Google Drive в Яндекс.Диск.
#
# Копирование идёт «облако → облако»: трафик не проходит через твой компьютер
# и не занимает место на сервере. Скрипт можно прерывать и запускать заново —
# rclone продолжит с места остановки.
#
# Использование:
#   bash 01-download.sh
#
# Переопределить пути можно переменными окружения:
#   SRC=gdrive:Takeout DST=yandex:Takeout bash 01-download.sh
#
set -uo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
LIB="$SCRIPT_DIR/lib.sh"

SRC="${SRC:-gdrive:Takeout}"            # откуда копируем
DST="${DST:-yandex:Takeout}"            # куда копируем
LOG="${LOG:-$HOME/takeout-download.log}" # лог (пишется и на экран, и в файл)
CHECK_LOG="${CHECK_LOG:-$HOME/takeout-download-check.log}"
LOCK="${LOCK:-/tmp/takeout-download.lock}"
TRANSFERS="${TRANSFERS:-6}"             # параллельных передач
CHECKERS="${CHECKERS:-16}"              # параллельных проверок
CHUNK="${CHUNK:-128M}"                  # размер чанка для Google Drive

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "!! $*"; exit 1; }

mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
# Всё, что печатает скрипт, идёт одновременно на экран и в лог.
exec > >(tee -a "$LOG") 2>&1

log "=== Google Takeout → Яндекс.Диск: копирование архивов"
log "источник: $SRC"
log "приёмник: $DST"
log "лог:      $LOG"

# ---------- защита от второго экземпляра ----------
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK"
  flock -n 9 || die "уже запущен другой экземпляр этого скрипта (lock: $LOCK)"
fi

# ---------- проверки ----------
command -v rclone >/dev/null 2>&1 || die "rclone не установлен (см. README)"

[ -f "$LIB" ] || die "нет $LIB (скачай lib.sh из репозитория)"
. "$LIB"
check_rclone_version || exit 1

rclone listremotes 2>/dev/null | grep -qx 'gdrive:' \
  || die "нет remote 'gdrive' в конфиге rclone (см. README, раздел «Настройка rclone»)"
rclone listremotes 2>/dev/null | grep -qx 'yandex:' \
  || die "нет remote 'yandex' в конфиге rclone (см. README, раздел «Настройка rclone»)"

log "=== размер источника"
rclone size "$SRC" --fast-list || die "не удалось прочитать $SRC — он существует?"

# Место проверяем до копирования, но не блокируем: если квота кончится,
# rclone всё равно скажет об этом внятно. Здесь важно предупредить заранее.
log "=== проверка места на приёмнике"
ALLOW_LOW_SPACE=1 check_dst_space "$SRC" "$DST" || true

rclone mkdir "$DST" || die "не удалось создать $DST"

# ---------- копирование ----------
log "=== копирование (можно отцепиться от screen, процесс продолжится)"
rclone copy "$SRC" "$DST" \
  --transfers "$TRANSFERS" \
  --checkers "$CHECKERS" \
  --drive-chunk-size "$CHUNK" \
  --retries 20 \
  --low-level-retries 50 \
  --stats 30s \
  --stats-one-line
copy_rc=$?
if [ "$copy_rc" -ne 0 ]; then
  log "!! rclone copy вернул код $copy_rc — часть файлов могла не скопироваться."
  log "   Это не приговор: сверка ниже покажет правду, а повторный запуск дольёт."
fi

# ---------- сверка ----------
log "=== сверка источника и копии"
if rclone check "$SRC" "$DST" --one-way --size-only >"$CHECK_LOG" 2>&1; then
  log "источник и копия совпадают"
else
  if grep -q "differences found" "$CHECK_LOG"; then
    log "!! есть расхождения:"
    grep -E "sizes differ|ERROR" "$CHECK_LOG" | head -20 | sed 's/^/   /' || true
    log "!! запусти скрипт ещё раз — он дольёт недостающие файлы"
    exit 1
  fi
  log "!! проверка не смогла выполниться (сеть или лимиты Google)."
  log "   Полный вывод: $CHECK_LOG"
  tail -5 "$CHECK_LOG" | sed 's/^/   /' || true
  exit 1
fi

log "=== готово: архивы лежат в $DST"
log "   дальше запускай 02-extract.sh"
