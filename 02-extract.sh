#!/usr/bin/env bash
#
# 02-extract.sh — распаковывает архивы Takeout с Яндекс.Диска и заливает
# содержимое обратно на Яндекс.Диск в папку GoogleTakeout.
#
# Этот же скрипт использует 03-direct.sh, когда источник — Google Диск
# (тогда SRC=gdrive:Takeout, LOOSE_MODE=copy).
#
# Работает в два прохода:
#   PHASE A — скачивает каждый архив и вытаскивает из него только *.json
#             (сайдкары с датами/GPS), складывая их в общий индекс.
#   PHASE B — снова проходит архивы, распаковывает полностью, встраивает
#             метаданные из индекса в фото и видео (exiftool) и заливает.
#
# Два прохода нужны потому, что Google режет Takeout по размеру и сайдкары
# часто оказываются в других архивах, чем сами фото. Один проход в таком
# случае не может сопоставить файл с его метаданными.
#
# Использование:
#   bash 02-extract.sh                  # полный цикл (A + B)
#   bash 02-extract.sh --no-embed       # без метаданных, JSON заливаются как есть
#   bash 02-extract.sh --dedupe         # + показать найденные дубли
#   bash 02-extract.sh --dedupe --yes   # + реально удалить дубли
#   bash 02-extract.sh --skip-harvest   # не скачивать архивы ради JSON (индекс готов)
#
# Скрипт можно прерывать и запускать заново: проход A продолжается с места
# остановки, проход B пропускает уже обработанные архивы.
#
# По умолчанию архивы идут по одному, как раньше. Если хочется быстрее,
# можно обрабатывать 2–4 архива одновременно: PARALLEL=2. Каждый архив
# получает свой слот $WORK/pN, так что распаковка и заливка идут параллельно,
# а состояние переживает перезапуск. run.sh спрашивает это при запуске.
#
# Рядом должны лежать embed.py и extract_long.py — их скачивает run.sh.
#
set -uo pipefail

SRC="${SRC:-yandex:Takeout}"             # где лежат архивы
DST="${DST:-yandex:GoogleTakeout}"       # куда распаковывать
WORK="${WORK:-/srv/takeout}"             # локальная рабочая папка
META="${META:-$WORK/meta}"               # индекс сайдкаров (общий на все архивы)
LOG="${LOG:-$HOME/takeout-extract.log}"  # лог (пишется и на экран, и в файл)
DONE="${DONE:-$HOME/.takeout-done}"      # список распакованных архивов
HARVESTED="${HARVESTED:-$HOME/.takeout-harvested}"  # список обработанных в проходе A
LOOSE="${LOOSE:-$HOME/.takeout-loose}"   # список перенесённых одиночных файлов
LOCK="${LOCK:-/tmp/takeout-extract.lock}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
EMBED_PY="$SCRIPT_DIR/embed.py"
EXTRACT_LONG_PY="$SCRIPT_DIR/extract_long.py"
LIB="$SCRIPT_DIR/lib.sh"

UP_TRANSFERS="${UP_TRANSFERS:-4}"        # параллельных заливок (Яндекс не любит много)
UP_CHECKERS="${UP_CHECKERS:-4}"          # параллельных проверок при заливке
TPSLIMIT="${TPSLIMIT:-8}"                # лимит запросов в секунду к Яндекс.Диску
DL_STREAMS="${DL_STREAMS:-4}"            # потоков на скачивание одного большого файла
DL_CUTOFF="${DL_CUTOFF:-64M}"            # с какого размера включать многопоточность

EMBED="${EMBED:-1}"                      # 1 — встраивать метаданные в файлы
LOOSE_MODE="${LOOSE_MODE:-move}"         # move — перенести .MOV/.wav, copy — скопировать
SKIP_HARVEST="${SKIP_HARVEST:-0}"        # 1 — не собирать сайдкары (индекс уже готов)
PARALLEL="${PARALLEL:-1}"                # 1 — по одному (как раньше); 2–4 — параллельно

YES=0
DEDUPE=0

usage() {
  cat <<'EOF'
02-extract.sh — распаковка архивов Google Takeout на Яндекс.Диске.

Использование:
  bash 02-extract.sh [--dedupe] [--yes] [--no-embed] [--skip-harvest]

  --dedupe     найти дубли по md5 (одинаковое содержимое в одной папке)
  --yes        разрешить удаление (без него всё работает в режиме показа)
  --no-embed   не встраивать метаданные, JSON-сайдкары залить как есть
  --skip-harvest  не собирать сайдкары (если индекс WORK/meta уже готов)
  PARALLEL=N   сколько архивов обрабатывать одновременно (по умолчанию 1)
  -h, --help   показать эту справку

Переменные окружения:
  SRC   где лежат архивы        (по умолчанию yandex:Takeout)
  DST   куда распаковывать      (по умолчанию yandex:GoogleTakeout)
  WORK  локальная рабочая папка (по умолчанию /srv/takeout)
  LOG   файл лога               (по умолчанию ~/takeout-extract.log)
EOF
}

for arg in "$@"; do
  case "$arg" in
    --dedupe)      DEDUPE=1 ;;
    --yes|-y)      YES=1 ;;
    --no-embed)    EMBED=0 ;;
    --skip-harvest) SKIP_HARVEST=1 ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "неизвестный аргумент: $arg (см. --help)" >&2; exit 2 ;;
  esac
done

log() { printf '[%s] %s%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${LOG_PREFIX:-}" "$*"; }
die() { log "!! $*"; exit 1; }

mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
# Всё, что печатает скрипт, идёт одновременно на экран и в лог.
exec > >(tee -a "$LOG") 2>&1

log "=== Google Takeout: распаковка"
log "архивы:   $SRC"
log "приёмник: $DST"
log "рабочая:  $WORK"
log "лог:      $LOG"

# ---------- защита от второго экземпляра ----------
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK"
  flock -n 9 || die "уже запущен другой экземпляр этого скрипта (lock: $LOCK)"
fi

# ---------- PHASE 0: проверки ----------
log "=== PHASE 0: проверки"
command -v rclone >/dev/null 2>&1 || die "rclone не установлен (см. README)"

[ -f "$LIB" ] || die "нет $LIB (скачай lib.sh из репозитория)"
. "$LIB"
check_rclone_version || exit 1
command -v 7z     >/dev/null 2>&1 || die "7z не установлен: apt install p7zip-full (см. README)"
command -v jq     >/dev/null 2>&1 || die "jq не установлен: apt install jq (см. README)"

rclone listremotes 2>/dev/null | grep -qx 'yandex:' \
  || die "нет remote 'yandex' в конфиге rclone (см. README)"

# Токен мог истечь, пока скрипт стоял. Лучше узнать это сейчас, чем после
# получаса распаковки.
check_remote_alive "источник" "$SRC" || exit 1

[ -f "$EXTRACT_LONG_PY" ] \
  || die "нет $EXTRACT_LONG_PY (скачай embed.py и extract_long.py из репозитория)"

if [ "$EMBED" -eq 1 ]; then
  [ -f "$EMBED_PY" ] \
    || die "нет $EMBED_PY (скачай embed.py и extract_long.py из репозитория)"
  command -v exiftool >/dev/null 2>&1 \
    || die "exiftool не установлен: apt install libimage-exiftool-perl (или запусти с --no-embed)"
  command -v python3 >/dev/null 2>&1 \
    || die "python3 не установлен: apt install python3 (или запусти с --no-embed)"
fi

mkdir -p "$WORK" "$META" || die "не удалось создать $WORK"
touch "$DONE" "$HARVESTED" "$LOOSE"

# PARALLEL: 1 — как раньше, по одному архиву. Больше ядер не нужно, узкое
# место — сеть и диск, но 2–3 архива заметно сокращают простой между
# скачиванием, распаковкой и заливкой. Включается только явно.
case "$PARALLEL" in ''|*[!0-9]*) PARALLEL=1 ;; esac
[ "$PARALLEL" -lt 1 ] && PARALLEL=1
[ "$PARALLEL" -gt 4 ] && PARALLEL=4
if command -v nproc >/dev/null 2>&1; then
  _cores=$(nproc)
  case "$_cores" in ''|*[!0-9]*) _cores=1 ;; esac
  [ "$_cores" -ge 1 ] && [ "$PARALLEL" -gt "$_cores" ] && PARALLEL="$_cores"
  unset _cores
fi
log "архивов одновременно: $PARALLEL"

log "свободное место в $WORK:"
df -h "$WORK" | tail -1



# Убирает сайдкары из дерева, предварительно сохранив их в индекс.
# В параллельном режиме воркеры пишут в один индекс — берём блокировку,
# чтобы никто не прочитал недописанный JSON.
harvest_tree() {
  local out="$SD/sidecars.local"
  if [ "$PARALLEL" -gt 1 ] && command -v flock >/dev/null 2>&1; then
    flock "$WORK/.meta.lock" python3 "$EMBED_PY" harvest "$1" "$META" "$out"
  else
    python3 "$EMBED_PY" harvest "$1" "$META" "$out"
  fi
}

# Кладёт JSON из временной папки в общий индекс.
merge_into_meta() {
  if [ "$PARALLEL" -gt 1 ] && command -v flock >/dev/null 2>&1; then
    flock "$WORK/.meta.lock" cp -a "$1/." "$META/"
  else
    cp -a "$1/." "$META/"
  fi
}

# Встраивает метаданные из индекса в файлы дерева.
embed_tree() {
  local args="$SD/exif.args"
  python3 "$EMBED_PY" embed "$1" "$META" "$args"
  [ -s "$args" ] || return 0
  exiftool -common_args -overwrite_original -m -q -q \
    -@ "$args" >>"$LOG" 2>&1
}

# ---------- список архивов ----------
# rclone lsf --format "sp" печатает размер и путь через табуляцию: размер
# нужен, чтобы разложить архивы по слотам примерно поровну.
ARCHIVES=()
ARCHIVE_SIZES=()
while IFS=$'\t' read -r size z; do
  [ -n "$z" ] || continue
  case "$size" in ''|*[!0-9]*) size=0 ;; esac
  ARCHIVES+=("$z")
  ARCHIVE_SIZES+=("$size"$'\t'"$z")
done < <(rclone lsf "$SRC" --files-only --format "sp" --separator $'\t' 2>/dev/null \
         | grep -Ei $'\t.*\.(zip|tgz|tar\.gz)$' \
         | sort -t "$(printf '\t')" -k2,2)

[ "${#ARCHIVES[@]}" -gt 0 ] || die "в $SRC не найдено архивов (.zip/.tgz/.tar.gz)"
log "архивов найдено: ${#ARCHIVES[@]}"

# Хватит ли места на Яндексе под распакованное. Обойти: ALLOW_LOW_SPACE=1
check_dst_space "$SRC" "$DST" || die "недостаточно места на приёмнике (обойти: ALLOW_LOW_SPACE=1)"

# Скачивает архив в WORK, если его ещё нет (или он недокачан).
fetch_archive() {
  local z="$1"
  local size have
  size=$(rclone lsjson "$SRC/$z" 2>/dev/null \
         | jq -r 'if type=="array" then (.[0].Size // 0) else (.Size // 0) end' 2>/dev/null)
  size=${size:-0}
  have=0
  [ -f "$WORK/$z" ] && have=$(stat -c%s "$WORK/$z" 2>/dev/null || echo 0)
  if [ "$size" -gt 0 ] && [ "$have" = "$size" ]; then
    log "  архив уже скачан"
    return 0
  fi
  # Убираем и недокачанный файл, и старые .partial от прошлых попыток.
  rm -f "$WORK/$z" "$WORK/$z".*.partial
  # Один поток с Яндекса часто даёт ~0.7 МБ/с, четыре — ~4 МБ/с.
  rclone copy "$SRC/$z" "$WORK" \
    --multi-thread-streams "$DL_STREAMS" \
    --multi-thread-cutoff "$DL_CUTOFF" \
    --retries 20 --low-level-retries 50 \
    --stats 15s --stats-one-line
}

# Проверка свободного места под архив (нужно примерно x2.5).
check_space() {
  local z="$1" size need free
  size=$(rclone lsjson "$SRC/$z" 2>/dev/null \
         | jq -r 'if type=="array" then (.[0].Size // 0) else (.Size // 0) end' 2>/dev/null)
  size=${size:-0}
  need=$(( size * 25 / 10 + 104857600 ))
  # df -Pk есть и в Linux, и в BSD/macOS; -B1 — только в GNU coreutils.
  free=$(df -Pk "$WORK" | awk 'NR==2 {print $4 * 1024}')
  free=${free:-0}
  if [ "$free" -lt "$need" ]; then
    log "!! мало места для $z: нужно ~$((need/1048576)) МиБ, свободно $((free/1048576)) МиБ"
    exit 1
  fi
}

# ---------- раскладка архивов по слотам ----------
# Сначала крупные, каждый — в слот с меньшей суммой (как LPT-планировщик).
# Разбиение детерминированное: при перезапуске архив попадёт в тот же слот,
# и уже распакованное дерево можно использовать.
SLOT_NAMES=()
SLOT_MAX=()
SLOT_BYTES=()

assign_slots() {
  local size z i best
  i=0
  while [ "$i" -lt "$PARALLEL" ]; do
    SLOT_NAMES[$i]=""
    SLOT_MAX[$i]=0
    SLOT_BYTES[$i]=0
    i=$((i + 1))
  done

  while IFS=$'\t' read -r size z; do
    [ -n "$z" ] || continue
    case "$size" in ''|*[!0-9]*) size=0 ;; esac
    best=0
    i=1
    while [ "$i" -lt "$PARALLEL" ]; do
      if [ "${SLOT_BYTES[$i]}" -lt "${SLOT_BYTES[$best]}" ]; then best=$i; fi
      i=$((i + 1))
    done
    SLOT_NAMES[$best]="${SLOT_NAMES[$best]}$z"$'\n'
    SLOT_BYTES[$best]=$(( SLOT_BYTES[$best] + size ))
    [ "$size" -gt "${SLOT_MAX[$best]}" ] && SLOT_MAX[$best]=$size
  done < <(printf '%s\n' ${ARCHIVE_SIZES[@]+"${ARCHIVE_SIZES[@]}"} \
           | sort -t "$(printf '\t')" -k1,1nr -k2,2)
}

slot_dir() { printf '%s/p%s' "$WORK" "$1"; }

# Готовит слоты: убирает деревья, которые уже не понадобятся.
prepare_slots() {
  local i sd cur
  i=0
  while [ "$i" -lt "$PARALLEL" ]; do
    sd=$(slot_dir "$i")
    mkdir -p "$sd" || die "не удалось создать $sd"
    cur=$(cat "$sd/.current" 2>/dev/null || true)
    if [ -n "$cur" ]; then
      if grep -qxF "$cur" "$DONE" 2>/dev/null; then
        log "  слот p$i: $cur уже готов, убираю дерево"
        rm -rf "$sd/x" "$sd/.current"
      elif ! printf '%s' "${SLOT_NAMES[$i]}" | grep -qxF "$cur"; then
        log "  слот p$i: $cur обрабатывается в другом слоте, дерево уберу"
        rm -rf "$sd/x" "$sd/.current"
      fi
    fi
    i=$((i + 1))
  done
  # Слоты, которые больше не используются (PARALLEL уменьшили).
  for sd in "$WORK"/p*; do
    [ -d "$sd" ] || continue
    i=${sd##*/p}
    case "$i" in ''|*[!0-9]*) continue ;; esac
    [ "$i" -lt "$PARALLEL" ] && continue
    rm -rf "$sd/x" "$sd/.current"
  done
}

# Сколько места нужно в пике: в каждом слоте одновременно живёт архив и его
# распакованное дерево (примерно 2.5× размера архива).
check_parallel_space() {
  local i total=0 need free
  i=0
  while [ "$i" -lt "$PARALLEL" ]; do
    total=$(( total + SLOT_MAX[$i] ))
    i=$((i + 1))
  done
  [ "$total" -gt 0 ] || return 0
  need=$(( total * 25 / 10 + 104857600 ))
  free=$(df -PB1 "$WORK" | awk 'NR==2 {print $4}')
  free=${free:-0}
  if [ "$free" -lt "$need" ]; then
    log "!! для $PARALLEL архивов одновременно нужно ~$((need / 1048576)) МиБ, свободно $((free / 1048576)) МиБ"
    log "   уменьши PARALLEL или освободи место в $WORK"
    exit 1
  fi
  log "  под $PARALLEL арх. одновременно нужно ~$((need / 1048576)) МиБ, свободно $((free / 1048576)) МиБ"
}

# Воркер слота: идёт по своему списку архивов и обрабатывает по одному.
# Сбой помечает $WORK/.stop — остальные воркеры доделывают текущий архив и
# выходят, чтобы не тянуть миграцию дальше с ошибкой.
run_slot() {
  local phase="$1" slot="$2" z
  SD=$(slot_dir "$slot")
  X="$SD/x"
  CUR="$SD/.current"
  SLOT_OK=0
  trap '[ "${SLOT_OK:-0}" = "1" ] || touch "$WORK/.stop"' EXIT
  [ "$PARALLEL" -gt 1 ] && LOG_PREFIX="[p$slot] "
  mkdir -p "$SD"

  while IFS= read -r z; do
    [ -n "$z" ] || continue
    if [ -f "$WORK/.stop" ]; then
      log "остановка: в другом слоте была ошибка"
      break
    fi
    if [ "$phase" = "A" ]; then
      harvest_one "$z"
    else
      extract_one "$z"
    fi
  done <<< "${SLOT_NAMES[$slot]}"

  SLOT_OK=1
}

# Запускает все слоты и ждёт их. Возвращает 1, если хоть один упал.
run_phase() {
  local phase="$1" i pid rc=0
  local pids=()
  rm -f "$WORK/.stop"

  i=0
  while [ "$i" -lt "$PARALLEL" ]; do
    ( run_slot "$phase" "$i" ) &
    pids[$i]=$!
    i=$((i + 1))
  done

  i=0
  while [ "$i" -lt "$PARALLEL" ]; do
    wait "${pids[$i]}" || rc=1
    i=$((i + 1))
  done
  rm -f "$WORK/.stop"
  return "$rc"
}

assign_slots
prepare_slots
check_parallel_space

# ---------- PHASE A: сбор сайдкаров ----------
harvest_one() {
  local z="$1" list exlog tmp json_count extracted rc lrc

  if grep -qxF "$z" "$HARVESTED" 2>/dev/null; then
    log "skip: $z (сайдкары уже собраны)"
    return 0
  fi

  log "harvest: $z"
  fetch_archive "$z" || { log "!! не удалось скачать: $z"; exit 1; }

  list="$SD/7z-list.log"
  exlog="$SD/7z-extract.log"
  tmp="$SD/harvest"

  # Сначала смотрим, есть ли в архиве JSON вообще. Это читает только
  # оглавление архива и сразу показывает, если 7z не понимает формат.
  7z l -slt "$WORK/$z" >"$list" 2>&1
  lrc=$?
  if [ "$lrc" -gt 1 ]; then
    log "!! не удалось прочитать архив $z (код $lrc)"
    tail -20 "$list" | sed 's/^/   /'
    exit 1
  fi

  json_count=$(grep -c 'Path = .*\.json$' "$list" || true)
  json_count=${json_count:-0}

  if [ "$json_count" -gt 0 ]; then
    # Извлекаем в папку слота, чтобы точно посчитать результат, а уже потом
    # сливаем в общий индекс. Так не перезаписываем чужие файлы и видим,
    # если 7z ничего не достал.
    rm -rf "$tmp"
    mkdir -p "$tmp"
    7z x -y -r -o"$tmp" "$WORK/$z" '*.json' >"$exlog" 2>&1
    rc=$?
    if [ "$rc" -gt 1 ]; then
      log "!! не удалось извлечь JSON из $z (код $rc)"
      tail -20 "$exlog" | sed 's/^/   /'
      exit 1
    fi
    extracted=$(find "$tmp" -type f -name '*.json' | wc -l)
    log "  JSON в архиве: $json_count, извлечено: $extracted"
    if [ "$extracted" -eq 0 ]; then
      log "!! 7z не извлёк ни одного JSON из $z"
      tail -20 "$exlog" | sed 's/^/   /'
      exit 1
    fi
    merge_into_meta "$tmp"
    rm -rf "$tmp"
  else
    log "  JSON в архиве нет"
  fi

  rm -f "$list" "$exlog"
  echo "$z" >> "$HARVESTED"
  rm -f "$WORK/$z"
}

if [ "$EMBED" -eq 1 ] && [ "$SKIP_HARVEST" -eq 0 ]; then
  log "=== PHASE A: сбор JSON-сайдкаров со всех архивов"
  log "    (каждый архив скачивается один раз, извлекаются только .json)"
  if ! run_phase A; then
    log "!! сбор сайдкаров прерван ошибкой"
    exit 1
  fi
  log "сайдкаров в индексе: $(find "$META" -name '*.json' | wc -l)"
elif [ "$EMBED" -eq 1 ]; then
  log "=== PHASE A пропущен (--skip-harvest): использую готовый индекс $META"
else
  log "=== PHASE A пропущен (--no-embed)"
fi

# ---------- PHASE B: распаковка ----------
log "=== PHASE B: распаковка архивов"

extract_one() {
  local z="$1" xlog other rc

  if grep -qxF "$z" "$DONE" 2>/dev/null; then
    log "skip: $z (уже распакован)"
    return 0
  fi

  log "archive: $z"
  check_space "$z"
  fetch_archive "$z" || { log "!! не удалось скачать: $z"; exit 1; }

  # Если распакованное осталось от прошлого запуска — не распаковываем заново.
  # Маркер .current защищает от путаницы: папка x принадлежит конкретному архиву.
  if [ "$(cat "$CUR" 2>/dev/null)" = "$z" ] \
     && [ -n "$(find "$X" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    log "  уже распаковано, пропускаю 7z"
  else
    rm -rf "$X"
    mkdir -p "$X"
    log "  распаковка..."
    case "${z,,}" in
      *.zip)
        rm -f "$SD/renamed.tsv"
        xlog="$SD/7z-x.log"
        7z x -y -bso0 -bsp0 -o"$X" "$WORK/$z" >"$xlog" 2>&1
        rc=$?
        if [ "${rc:-1}" -gt 1 ] && grep -q 'File name too long' "$xlog"; then
          log "  !! слишком длинные имена — извлекаю с укороченными"
          if ! command -v python3 >/dev/null 2>&1; then
            log "!! python3 не установлен, не могу обойти длинное имя"
            tail -20 "$xlog" | sed 's/^/   /'
            rm -rf "$X" "$CUR"
            exit 1
          fi
          if ! python3 "$EXTRACT_LONG_PY" "$WORK/$z" "$X" "$META" "$SD/renamed.tsv"; then
            log "!! не удалось извлечь длинные имена"
            tail -20 "$xlog" | sed 's/^/   /'
            rm -rf "$X" "$CUR"
            exit 1
          fi
          if [ -s "$SD/renamed.tsv" ]; then
            cat "$SD/renamed.tsv" >> "$HOME/takeout-renamed.tsv"
            log "  переименовано: $(wc -l < "$SD/renamed.tsv") (см. ~/takeout-renamed.tsv)"
          fi
          other=$(grep '^ERROR:' "$xlog" | grep -v 'File name too long' || true)
          if [ -n "$other" ]; then
            log "!! в архиве есть другие ошибки распаковки:"
            printf '%s\n' "$other" | head -20 | sed 's/^/   /'
            rm -rf "$X" "$CUR"
            exit 1
          fi
          rc=1
        fi
        ;;
      *)
        tar -xzf "$WORK/$z" -C "$X"
        rc=$?
        ;;
    esac
    # 7z: 0 — ок, 1 — предупреждение, 2+ — фатальная ошибка.
    # tar: 0 — ок, 1 — предупреждение, 2+ — фатальная ошибка.
    if [ "${rc:-1}" -gt 1 ]; then
      log "!! ошибка распаковки (код $rc): $z"
      log "   архив оставлен в $WORK/$z для разбора"
      rm -rf "$X" "$CUR"
      exit 1
    fi
    if [ -z "$(find "$X" -mindepth 1 -print -quit 2>/dev/null)" ]; then
      log "!! архив распаковался в пустоту: $z"
      rm -rf "$X" "$CUR"
      exit 1
    fi
    # Пишем .current только после успешной распаковки. Иначе при сбое
    # повторный запуск решил бы, что x/ уже готов, и залил бы обрывок.
    printf '%s\n' "$z" > "$CUR"
  fi

  if [ "$EMBED" -eq 1 ]; then
    log "  встраиваю метаданные (exiftool)..."
    harvest_tree "$X"
    if embed_tree "$X"; then
      # Сайдкары уже в индексе — из дерева их можно убрать.
      [ -s "$SD/sidecars.local" ] && tr '\n' '\0' < "$SD/sidecars.local" | xargs -0 rm -f
      log "  сайдкары .json убраны из дерева (метаданные внутри файлов)"
    else
      log "  !! exiftool вернул ошибку — JSON-сайдкары останутся и будут залиты"
    fi
  fi

  log "  заливаю в $DST ..."
  if ! rclone copy "$X" "$DST" \
        --transfers "$UP_TRANSFERS" --checkers "$UP_CHECKERS" \
        --tpslimit "$TPSLIMIT" --tpslimit-burst "$TPSLIMIT" \
        --size-only \
        --retries 20 --low-level-retries 50 \
        --stats 30s --stats-one-line; then
    log "!! не удалось залить: $z (возможно, лимит запросов Яндекса — 429)"
    log "   архив оставлен в $WORK/$z, распакованное — в $X"
    log "   просто запусти скрипт ещё раз: загруженное пропустится"
    exit 1
  fi

  log "  проверяю размеры в приёмнике..."
  if ! rclone check "$X" "$DST" --size-only --one-way 2>&1 | tee -a "$LOG"; then
    log "!! проверка не прошла: в приёмнике не хватает файлов или размеры не совпали"
    log "   архив оставлен в $WORK/$z, распакованное — в $X"
    log "   запусти скрипт ещё раз: уже залитые файлы пропустятся"
    exit 1
  fi

  echo "$z" >> "$DONE"
  log "ok: $z"
  rm -rf "$X" "$WORK/$z" "$CUR"
  rm -f "$SD/7z-x.log" "$SD/renamed.tsv"
}

if ! run_phase B; then
  log "!! распаковка прервана ошибкой"
  log "   недоделанное лежит в $WORK/p*/ — следующий запуск продолжит с него"
  exit 1
fi

# ---------- PHASE 2: одиночные файлы ----------
# Google кладёт в корень Takeout отдельные .MOV/.wav, не входящие в архивы.
# В обычном режиме их надо ПЕРЕНЕСТИ (moveto): так не тратится трафик.
# В прямом режиме (03-direct.sh) источник — Google, поэтому только COPY:
# ничего в Google не удаляем.
log "=== PHASE 2: одиночные файлы (.mov/.wav), режим: $LOOSE_MODE"

PDIR=$(rclone lsf "$DST/Takeout" --dirs-only 2>/dev/null \
       | sed 's:/$::' \
       | grep -Ei '^(Google Фото|Google Photos)$' \
       | head -1)
PDIR="${PDIR:-Google Фото}"
DESTP="$DST/Takeout/$PDIR"
rclone mkdir "$DESTP" 2>/dev/null || true

while IFS= read -r f; do
  [ -n "$f" ] || continue
  if grep -qxF "$f" "$LOOSE" 2>/dev/null; then
    if [ "$LOOSE_MODE" = "copy" ]; then
      log "skip: $f (уже скопирован)"
    else
      log "skip: $f (уже перенесён)"
    fi
    continue
  fi
  if rclone lsf "$DESTP" --files-only 2>/dev/null | grep -qxF "$f"; then
    log "уже в приёмнике: $f"
  else
    if [ "$LOOSE_MODE" = "copy" ]; then
      log "copy: $f"
      if ! rclone copyto "$SRC/$f" "$DESTP/$f" \
            --retries 20 --low-level-retries 50 \
            --stats 15s --stats-one-line; then
        log "!! не удалось скопировать: $f"
        exit 1
      fi
    else
      log "move: $f"
      if ! rclone moveto "$SRC/$f" "$DESTP/$f" \
            --retries 20 --low-level-retries 50 \
            --stats 15s --stats-one-line; then
        log "!! не удалось перенести: $f"
        exit 1
      fi
    fi
  fi
  echo "$f" >> "$LOOSE"
done < <(rclone lsf "$SRC" --files-only 2>/dev/null | grep -iE '\.(mov|wav)$' | sort)

# ---------- PHASE 3: дубли (опционально) ----------
if [ "$DEDUPE" -eq 1 ]; then
  log "=== PHASE 3: поиск дублей в $DST/Takeout/$PDIR"
  base="$DST/Takeout/$PDIR"
  list="$WORK/md5.txt"
  plan="$WORK/dedupe.txt"

  if ! rclone hashsum md5 "$base" -R --output-file "$list"; then
    log "!! не удалось посчитать md5 — пропускаю поиск дублей"
  elif [ ! -s "$list" ]; then
    log "файлов не найдено"
  else
    # Группируем по (папка, md5, «корень имени»). Внутри одной папки
    # одинаковое содержимое с похожим именем — это артефакт Takeout.
    # Файлы из разных папок (разные альбомы) не трогаем.
    awk '
      {
        h = $1
        $1 = ""
        sub(/^[ \t]+/, "")
        p = $0
        if (match(p, /\/[^\/]*$/)) { dir = substr(p, 1, RSTART - 1); b = substr(p, RSTART + 1) }
        else { dir = "."; b = p }
        stem = b
        sub(/\.[^.]*$/, "", stem)
        while (stem ~ /\([0-9][0-9]*\)$/) sub(/\([0-9][0-9]*\)$/, "", stem)
        while (stem ~ /-[0-9][0-9][0-9]$/) sub(/-[0-9][0-9][0-9]$/, "", stem)
        key = dir "|" h "|" stem
        if (key in best) {
          if (length(p) < length(best[key])) { print best[key]; best[key] = p }
          else { print p }
        } else {
          best[key] = p
        }
      }
    ' "$list" > "$plan"

    n=$(wc -l < "$plan" | tr -d ' ')
    if [ "$n" -eq 0 ]; then
      log "дублей не найдено"
    else
      log "найдено дублей: $n"
      head -50 "$plan" | sed 's/^/   - /'
      [ "$n" -gt 50 ] && log "   ... и ещё $((n - 50))"
      if [ "$YES" -eq 1 ]; then
        while IFS= read -r p; do
          log "удаляю: $p"
          rclone deletefile "$base/$p" || log "!! не удалилось: $p"
        done < "$plan"
      else
        log "это пробный прогон. Чтобы удалить — запусти с --yes"
      fi
    fi
  fi
fi

# ---------- PHASE 4: отчёт ----------
log "=== PHASE 4: отчёт"
rclone size "$DST" --fast-list || true
log "папки верхнего уровня в $DST/Takeout:"
rclone lsf "$DST/Takeout" --dirs-only 2>/dev/null | sed 's/^/   /' || true

if [ "$EMBED" -eq 1 ]; then
  left=$(find "$META" -name '*.json' | wc -l)
  if [ "$left" -gt 0 ]; then
    log "сайдкаров без своего файла: $left (остались в $META, на Диск не залиты)"
  fi
fi

log "=== готово"
