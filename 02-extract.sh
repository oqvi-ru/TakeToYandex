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
# Режим --single-pass (действие 5) отказывается от этой точности: архив
# качается один раз, метаданные не встраиваются, а JSON складываются в
# подпапку META_DIR (по умолчанию Takeout/metadata) — см. sidecars_to_meta.py.
#
# Использование:
#   bash 02-extract.sh                  # полный цикл (A + B)
#   bash 02-extract.sh --no-embed       # без метаданных, JSON заливаются как есть
#   bash 02-extract.sh --single-pass    # один проход: JSON в папку META_DIR
#   bash 02-extract.sh --dedupe         # + показать найденные дубли
#   bash 02-extract.sh --dedupe --yes   # + реально удалить дубли
#   bash 02-extract.sh --skip-harvest   # не скачивать архивы ради JSON (индекс готов)
#
# Скрипт можно прерывать и запускать заново: проход A продолжается с места
# остановки, проход B пропускает уже обработанные архивы.
#
# Рядом должны лежать embed.py, extract_long.py и sidecars_to_meta.py —
# их скачивает run.sh.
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
SIDECARS_PY="$SCRIPT_DIR/sidecars_to_meta.py"

UP_TRANSFERS="${UP_TRANSFERS:-4}"        # параллельных заливок (Яндекс не любит много)
UP_CHECKERS="${UP_CHECKERS:-4}"          # параллельных проверок при заливке
TPSLIMIT="${TPSLIMIT:-8}"                # лимит запросов в секунду к Яндекс.Диску
DL_STREAMS="${DL_STREAMS:-4}"            # потоков на скачивание одного большого файла
DL_CUTOFF="${DL_CUTOFF:-64M}"            # с какого размера включать многопоточность

EMBED="${EMBED:-1}"                      # 1 — встраивать метаданные в файлы
LOOSE_MODE="${LOOSE_MODE:-move}"         # move — перенести .MOV/.wav, copy — скопировать
SKIP_HARVEST="${SKIP_HARVEST:-0}"        # 1 — не собирать сайдкары (индекс уже готов)
SINGLE_PASS="${SINGLE_PASS:-0}"          # 1 — один проход, JSON в папку META_DIR
META_DIR="${META_DIR:-metadata}"         # имя папки для JSON в режиме одного прохода

YES=0
DEDUPE=0

usage() {
  cat <<'EOF'
02-extract.sh — распаковка архивов Google Takeout на Яндекс.Диске.

Использование:
  bash 02-extract.sh [--dedupe] [--yes] [--no-embed] [--skip-harvest] [--single-pass]

  --dedupe     найти дубли по md5 (одинаковое содержимое в одной папке)
  --yes        разрешить удаление (без него всё работает в режиме показа)
  --no-embed   не встраивать метаданные, JSON-сайдкары залить как есть
  --skip-harvest  не собирать сайдкары (если индекс WORK/meta уже готов)
  --single-pass   один проход: не собирать сайдкары со всех архивов и не
                  встраивать метаданные, а сложить JSON в папку META_DIR
                  (по умолчанию Takeout/metadata). Экономит второе
                  скачивание каждого архива.
  -h, --help   показать эту справку

Переменные окружения:
  SRC   где лежат архивы        (по умолчанию yandex:Takeout)
  DST   куда распаковывать      (по умолчанию yandex:GoogleTakeout)
  WORK  локальная рабочая папка (по умолчанию /srv/takeout)
  LOG   файл лога               (по умолчанию ~/takeout-extract.log)
  META_DIR  имя папки для JSON в режиме --single-pass (по умолчанию metadata)
EOF
}

for arg in "$@"; do
  case "$arg" in
    --dedupe)      DEDUPE=1 ;;
    --yes|-y)      YES=1 ;;
    --no-embed)    EMBED=0 ;;
    --skip-harvest) SKIP_HARVEST=1 ;;
    --single-pass) SINGLE_PASS=1; EMBED=0 ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "неизвестный аргумент: $arg (см. --help)" >&2; exit 2 ;;
  esac
done

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "!! $*"; exit 1; }

mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
# Всё, что печатает скрипт, идёт одновременно на экран и в лог.
exec > >(tee -a "$LOG") 2>&1

log "=== Google Takeout: распаковка"
log "архивы:   $SRC"
log "приёмник: $DST"
log "рабочая:  $WORK"
log "лог:      $LOG"
if [ "$SINGLE_PASS" -eq 1 ]; then
  log "режим:    один проход, JSON → Takeout/$META_DIR (без exiftool)"
else
  log "режим:    два прохода, метаданные встраиваются в файлы"
fi

# ---------- защита от второго экземпляра ----------
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK"
  flock -n 9 || die "уже запущен другой экземпляр этого скрипта (lock: $LOCK)"
fi

# ---------- PHASE 0: проверки ----------
log "=== PHASE 0: проверки"
command -v rclone >/dev/null 2>&1 || die "rclone не установлен (см. README)"
command -v 7z     >/dev/null 2>&1 || die "7z не установлен: apt install p7zip-full (см. README)"
command -v jq     >/dev/null 2>&1 || die "jq не установлен: apt install jq (см. README)"

rclone listremotes 2>/dev/null | grep -qx 'yandex:' \
  || die "нет remote 'yandex' в конфиге rclone (см. README)"

[ -f "$EXTRACT_LONG_PY" ] \
  || die "нет $EXTRACT_LONG_PY (скачай embed.py и extract_long.py из репозитория)"

if [ "$SINGLE_PASS" -eq 1 ]; then
  [ -f "$SIDECARS_PY" ] \
    || die "нет $SIDECARS_PY (скачай sidecars_to_meta.py из репозитория)"
  command -v python3 >/dev/null 2>&1 \
    || die "python3 не установлен: apt install python3"
fi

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

log "свободное место в $WORK:"
df -h "$WORK" | tail -1



# Убирает сайдкары из дерева, предварительно сохранив их в индекс.
harvest_tree() {
  python3 "$EMBED_PY" harvest "$1" "$META" "$WORK/sidecars.local"
}

# Встраивает метаданные из индекса в файлы дерева.
embed_tree() {
  python3 "$EMBED_PY" embed "$1" "$META" "$WORK/exif.args"
  [ -s "$WORK/exif.args" ] || return 0
  exiftool -common_args -overwrite_original -m -q -q \
    -@ "$WORK/exif.args" >>"$LOG" 2>&1
}

# ---------- список архивов ----------
ARCHIVES=()
while IFS= read -r z; do
  [ -n "$z" ] && ARCHIVES+=("$z")
done < <(rclone lsf "$SRC" --files-only 2>/dev/null | grep -Ei '\.(zip|tgz|tar\.gz)$' | sort)

[ "${#ARCHIVES[@]}" -gt 0 ] || die "в $SRC не найдено архивов (.zip/.tgz/.tar.gz)"
log "архивов найдено: ${#ARCHIVES[@]}"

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
  free=$(df -PB1 "$WORK" | awk 'NR==2 {print $4}')
  free=${free:-0}
  if [ "$free" -lt "$need" ]; then
    log "!! мало места для $z: нужно ~$((need/1048576)) МиБ, свободно $((free/1048576)) МиБ"
    exit 1
  fi
}

# ---------- PHASE A: сбор сайдкаров ----------
if [ "$EMBED" -eq 1 ] && [ "$SKIP_HARVEST" -eq 0 ]; then
  log "=== PHASE A: сбор JSON-сайдкаров со всех архивов"
  log "    (каждый архив скачивается один раз, извлекаются только .json)"
  for z in "${ARCHIVES[@]}"; do
    if grep -qxF "$z" "$HARVESTED" 2>/dev/null; then
      log "skip: $z (сайдкары уже собраны)"
      continue
    fi

    log "harvest: $z"
    fetch_archive "$z" || { log "!! не удалось скачать: $z"; exit 1; }

    list="$WORK/7z-list.log"
    exlog="$WORK/7z-extract.log"
    tmp="$WORK/harvest"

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
      # Извлекаем во временную папку, чтобы точно посчитать результат,
      # а уже потом сливаем в общий индекс. Так не перезаписываем чужие
      # файлы и видим, если 7z ничего не достал.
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
      cp -a "$tmp/." "$META/"
      rm -rf "$tmp"
    else
      log "  JSON в архиве нет"
    fi

    rm -f "$list" "$exlog"
    echo "$z" >> "$HARVESTED"
    rm -f "$WORK/$z"
  done
  log "сайдкаров в индексе: $(find "$META" -name '*.json' | wc -l)"
elif [ "$EMBED" -eq 1 ]; then
  log "=== PHASE A пропущен (--skip-harvest): использую готовый индекс $META"
else
  if [ "$SINGLE_PASS" -eq 1 ]; then
    log "=== PHASE A пропущен (режим одного прохода)"
  else
    log "=== PHASE A пропущен (--no-embed)"
  fi
fi

# ---------- PHASE B: распаковка ----------
log "=== PHASE B: распаковка архивов"
for z in "${ARCHIVES[@]}"; do
  if grep -qxF "$z" "$DONE" 2>/dev/null; then
    log "skip: $z (уже распакован)"
    continue
  fi

  log "archive: $z"
  check_space "$z"
  fetch_archive "$z" || { log "!! не удалось скачать: $z"; exit 1; }

  # Если распакованное осталось от прошлого запуска — не распаковываем заново.
  # Маркер .current защищает от путаницы: папка x принадлежит конкретному архиву.
  if [ "$(cat "$WORK/.current" 2>/dev/null)" = "$z" ] \
     && [ -n "$(find "$WORK/x" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    log "  уже распаковано, пропускаю 7z"
  else
    rm -rf "$WORK/x"
    mkdir -p "$WORK/x"
    log "  распаковка..."
    case "${z,,}" in
      *.zip)
        rm -f "$WORK/renamed.tsv"
        xlog="$WORK/7z-x.log"
        7z x -y -bso0 -bsp0 -o"$WORK/x" "$WORK/$z" >"$xlog" 2>&1
        rc=$?
        if [ "${rc:-1}" -gt 1 ] && grep -q 'File name too long' "$xlog"; then
          log "  !! слишком длинные имена — извлекаю с укороченными"
          if ! command -v python3 >/dev/null 2>&1; then
            log "!! python3 не установлен, не могу обойти длинное имя"
            tail -20 "$xlog" | sed 's/^/   /'
            rm -rf "$WORK/x" "$WORK/.current"
            exit 1
          fi
          if ! python3 "$EXTRACT_LONG_PY" "$WORK/$z" "$WORK/x" "$META" "$WORK/renamed.tsv"; then
            log "!! не удалось извлечь длинные имена"
            tail -20 "$xlog" | sed 's/^/   /'
            rm -rf "$WORK/x" "$WORK/.current"
            exit 1
          fi
          if [ -s "$WORK/renamed.tsv" ]; then
            cat "$WORK/renamed.tsv" >> "$HOME/takeout-renamed.tsv"
            log "  переименовано: $(wc -l < "$WORK/renamed.tsv") (см. ~/takeout-renamed.tsv)"
          fi
          other=$(grep '^ERROR:' "$xlog" | grep -v 'File name too long' || true)
          if [ -n "$other" ]; then
            log "!! в архиве есть другие ошибки распаковки:"
            printf '%s\n' "$other" | head -20 | sed 's/^/   /'
            rm -rf "$WORK/x" "$WORK/.current"
            exit 1
          fi
          rc=1
        fi
        ;;
      *)
        tar -xzf "$WORK/$z" -C "$WORK/x"
        rc=$?
        ;;
    esac
    # 7z: 0 — ок, 1 — предупреждение, 2+ — фатальная ошибка.
    # tar: 0 — ок, 1 — предупреждение, 2+ — фатальная ошибка.
    if [ "${rc:-1}" -gt 1 ]; then
      log "!! ошибка распаковки (код $rc): $z"
      log "   архив оставлен в $WORK/$z для разбора"
      rm -rf "$WORK/x" "$WORK/.current"
      exit 1
    fi
    if [ -z "$(find "$WORK/x" -mindepth 1 -print -quit 2>/dev/null)" ]; then
      log "!! архив распаковался в пустоту: $z"
      rm -rf "$WORK/x" "$WORK/.current"
      exit 1
    fi
    # Пишем .current только после успешной распаковки. Иначе при сбое
    # повторный запуск решил бы, что x/ уже готов, и залил бы обрывок.
    printf '%s\n' "$z" > "$WORK/.current"
  fi

  if [ "$SINGLE_PASS" -eq 1 ]; then
    log "  раскладываю JSON-сайдкары в $META_DIR ..."
    if ! python3 "$SIDECARS_PY" "$WORK/x" "$META_DIR"; then
      log "!! не удалось разложить JSON в $META_DIR"
      log "   архив оставлен в $WORK/$z, распакованное — в $WORK/x"
      exit 1
    fi
  elif [ "$EMBED" -eq 1 ]; then
    log "  встраиваю метаданные (exiftool)..."
    harvest_tree "$WORK/x"
    if embed_tree "$WORK/x"; then
      # Сайдкары уже в индексе — из дерева их можно убрать.
      [ -s "$WORK/sidecars.local" ] && tr '\n' '\0' < "$WORK/sidecars.local" | xargs -0 rm -f
      log "  сайдкары .json убраны из дерева (метаданные внутри файлов)"
    else
      log "  !! exiftool вернул ошибку — JSON-сайдкары останутся и будут залиты"
    fi
  fi

  log "  заливаю в $DST ..."
  if ! rclone copy "$WORK/x" "$DST" \
        --transfers "$UP_TRANSFERS" --checkers "$UP_CHECKERS" \
        --tpslimit "$TPSLIMIT" --tpslimit-burst "$TPSLIMIT" \
        --ignore-existing \
        --retries 20 --low-level-retries 50 \
        --stats 30s --stats-one-line; then
    log "!! не удалось залить: $z (возможно, лимит запросов Яндекса — 429)"
    log "   архив оставлен в $WORK/$z, распакованное — в $WORK/x"
    log "   просто запусти скрипт ещё раз: загруженное пропустится"
    exit 1
  fi

  log "  проверяю размеры в приёмнике..."
  if ! rclone check "$WORK/x" "$DST" --size-only --one-way 2>&1 | tee -a "$LOG"; then
    log "!! проверка не прошла: в приёмнике не хватает файлов или размеры не совпали"
    log "   архив оставлен в $WORK/$z, распакованное — в $WORK/x"
    log "   запусти скрипт ещё раз: уже залитые файлы пропустятся"
    exit 1
  fi

  echo "$z" >> "$DONE"
  log "ok: $z"
  rm -rf "$WORK/x" "$WORK/$z" "$WORK/.current"
  rm -f "$WORK/7z-x.log" "$WORK/renamed.tsv"
done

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
