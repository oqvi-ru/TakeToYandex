#!/usr/bin/env bash
#
# 02-extract.sh — распаковывает архивы Takeout с Яндекс.Диска и заливает
# содержимое обратно на Яндекс.Диск в папку GoogleTakeout.
#
# Один архив за раз: скачали локально → распаковали → встроили метаданные
# из JSON-сайдкаров в сами файлы (exiftool) → залили на Диск → удалили
# локальную копию. Поэтому на сервере нужно место примерно в 2.5 раза
# больше самого большого архива.
#
# Использование:
#   bash 02-extract.sh                  # распаковка + встраивание метаданных
#   bash 02-extract.sh --no-embed       # только даты файлов, JSON оставить
#   bash 02-extract.sh --dedupe         # + показать найденные дубли
#   bash 02-extract.sh --dedupe --yes   # + реально удалить дубли
#
# Скрипт можно прерывать и запускать заново: уже обработанные архивы
# пропускаются, недокачанные — докачиваются, залитое — не заливается повторно.
#
set -uo pipefail

SRC="${SRC:-yandex:Takeout}"             # где лежат архивы
DST="${DST:-yandex:GoogleTakeout}"       # куда распаковывать
WORK="${WORK:-/srv/takeout}"             # локальная рабочая папка
LOG="${LOG:-$HOME/takeout-extract.log}"  # лог (пишется и на экран, и в файл)
DONE="${DONE:-$HOME/.takeout-done}"      # список уже распакованных архивов
LOOSE="${LOOSE:-$HOME/.takeout-loose}"   # список уже перенесённых одиночных файлов
LOCK="${LOCK:-/tmp/takeout-extract.lock}"
EMBED_PY="$WORK/.embed.py"

UP_TRANSFERS="${UP_TRANSFERS:-4}"        # параллельных заливок (Яндекс не любит много)
UP_CHECKERS="${UP_CHECKERS:-4}"          # параллельных проверок при заливке
TPSLIMIT="${TPSLIMIT:-8}"                # лимит запросов в секунду к Яндекс.Диску

EMBED="${EMBED:-1}"                      # 1 — встраивать метаданные в файлы
KEEP_JSON="${KEEP_JSON:-0}"              # 1 — оставить .json-сайдкары и залить их

YES=0
DEDUPE=0

usage() {
  cat <<'EOF'
02-extract.sh — распаковка архивов Google Takeout на Яндекс.Диске.

Использование:
  bash 02-extract.sh [--dedupe] [--yes] [--no-embed] [--keep-json]

  --dedupe     найти дубли по md5 (одинаковое содержимое в одной папке)
  --yes        разрешить удаление (без него всё работает в режиме показа)
  --no-embed   не встраивать метаданные, только выставить даты файлов
  --keep-json  не удалять .json-сайдкары после встраивания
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
    --dedupe)    DEDUPE=1 ;;
    --yes|-y)    YES=1 ;;
    --no-embed)  EMBED=0 ;;
    --keep-json) KEEP_JSON=1 ;;
    -h|--help)   usage; exit 0 ;;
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

mkdir -p "$WORK" || die "не удалось создать $WORK"
touch "$DONE" "$LOOSE"

# ---------- помощник для встраивания метаданных ----------
EMBED_OK=0
if [ "$EMBED" -eq 1 ]; then
  if command -v exiftool >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
    EMBED_OK=1
  else
    log "!! exiftool или python3 не найдены — метаданные встраиваться не будут"
    log "   поставь: apt install -y libimage-exiftool-perl python3"
    log "   JSON-сайдкары останутся и будут залиты на Диск"
  fi
fi

if [ "$EMBED_OK" -eq 1 ]; then
  cat > "$EMBED_PY" <<'PY'
import datetime
import json
import os
import sys

root, args_out, del_out = sys.argv[1], sys.argv[2], sys.argv[3]

IMAGE_EXT = {'.jpg', '.jpeg', '.heic', '.heif', '.png', '.tif', '.tiff',
             '.dng', '.webp', '.gif'}
VIDEO_EXT = {'.mp4', '.mov', '.m4v', '.3gp', '.avi', '.mkv', '.webm'}


def exif_time(ts):
    try:
        t = float(ts)
    except (TypeError, ValueError):
        return None
    if t <= 0:
        return None
    return datetime.datetime.fromtimestamp(
        t, datetime.timezone.utc).strftime('%Y:%m:%d %H:%M:%S')


def read_json(path):
    try:
        with open(path, 'r', encoding='utf-8', errors='replace') as f:
            return json.load(f)
    except Exception:
        return None


def media_for(jpath):
    base = jpath[:-5]  # убираем ".json"
    candidates = [base]
    suffix = '.supplemental-metadata'
    if base.endswith(suffix):
        candidates.append(base[:-len(suffix)])
    for c in candidates:
        if os.path.isfile(c):
            return c
    return None


entries = {}   # media -> {ts, lat, lon, desc}
sidecars = {}  # media -> [json, ...]

for dirpath, _dirnames, filenames in os.walk(root):
    for name in filenames:
        if not name.lower().endswith('.json'):
            continue
        j = os.path.join(dirpath, name)
        media = media_for(j)
        if not media:
            continue
        data = read_json(j)
        if not isinstance(data, dict):
            continue

        e = entries.setdefault(media, {})
        sidecars.setdefault(media, []).append(j)

        ts = None
        for key in ('photoTakenTime', 'creationTime', 'takenTime'):
            v = data.get(key)
            if isinstance(v, dict) and v.get('timestamp'):
                ts = v['timestamp']
                break
        if ts and 'ts' not in e:
            e['ts'] = ts

        geo = data.get('geoDataExif') or data.get('geoData')
        if isinstance(geo, dict) and 'lat' not in e:
            try:
                lat = float(geo.get('latitude') or 0)
                lon = float(geo.get('longitude') or 0)
            except (TypeError, ValueError):
                lat = lon = 0.0
            if abs(lat) > 0.0001 or abs(lon) > 0.0001:
                e['lat'] = lat
                e['lon'] = lon

        desc = data.get('description')
        if isinstance(desc, str) and desc.strip() and 'desc' not in e:
            e['desc'] = ' '.join(desc.split())

args = []
deletes = []
embedded = 0

for media, e in entries.items():
    ts = e.get('ts')
    if ts:
        try:
            t = float(ts)
            os.utime(media, (t, t))
        except Exception:
            pass

    ext = os.path.splitext(media)[1].lower()
    is_image = ext in IMAGE_EXT
    is_video = ext in VIDEO_EXT
    if not (is_image or is_video):
        continue

    lines = []
    stamp = exif_time(ts)
    if stamp:
        if is_image:
            lines.append('-DateTimeOriginal=' + stamp)
        lines.append('-CreateDate=' + stamp)
        lines.append('-ModifyDate=' + stamp)

    if is_image:
        if 'lat' in e:
            lat, lon = e['lat'], e['lon']
            lines.append('-GPSLatitude=%.8f' % abs(lat))
            lines.append('-GPSLatitudeRef=' + ('N' if lat >= 0 else 'S'))
            lines.append('-GPSLongitude=%.8f' % abs(lon))
            lines.append('-GPSLongitudeRef=' + ('E' if lon >= 0 else 'W'))
        if 'desc' in e:
            lines.append('-ImageDescription=' + e['desc'])
            lines.append('-XMP:Description=' + e['desc'])

    if not lines:
        continue

    args.append(media)
    args.extend(lines)
    args.append('-execute')
    deletes.extend(sidecars.get(media, []))
    embedded += 1

with open(args_out, 'w', encoding='utf-8') as f:
    if args:
        f.write('\n'.join(args) + '\n')
with open(del_out, 'w', encoding='utf-8') as f:
    if deletes:
        f.write('\n'.join(deletes) + '\n')

print('  метаданные: файлов %d, сайдкаров %d' % (embedded, len(deletes)))
PY
fi

# Встраивает метаданные из .json в сами файлы и удаляет сайдкары.
embed_metadata() {
  local dir="$1"
  if [ "$EMBED_OK" -eq 1 ]; then
    log "  встраиваю метаданные (exiftool)..."
    if ! python3 "$EMBED_PY" "$dir" "$WORK/exif.args" "$WORK/json.del"; then
      log "  !! помощник упал — JSON-сайдкары оставляю как есть"
      return 0
    fi
    if [ -s "$WORK/exif.args" ]; then
      if exiftool -common_args -overwrite_original -m -q -q \
            -@ "$WORK/exif.args" >>"$LOG" 2>&1; then
        if [ "$KEEP_JSON" -eq 0 ] && [ -s "$WORK/json.del" ]; then
          tr '\n' '\0' < "$WORK/json.del" | xargs -0 rm -f
          log "  сайдкары .json удалены (метаданные теперь внутри файлов)"
        fi
      else
        log "  !! exiftool вернул ошибку — JSON-сайдкары оставляю"
      fi
    fi
  else
    # Без exiftool — хотя бы выставляем дату файла по сайдкару.
    find "$dir" -name '*.json' -print0 2>/dev/null | while IFS= read -r -d '' j; do
      f="${j%.json}"
      [ -f "$f" ] || continue
      ts=$(jq -r '.photoTakenTime.timestamp // .creationTime.timestamp // empty' "$j" 2>/dev/null)
      [ -n "$ts" ] && touch -d "@$ts" "$f" 2>/dev/null
    done
  fi
}

log "свободное место в $WORK:"
df -h "$WORK" | tail -1

# Собираем список архивов один раз.
ARCHIVES=()
while IFS= read -r z; do
  [ -n "$z" ] && ARCHIVES+=("$z")
done < <(rclone lsf "$SRC" --files-only 2>/dev/null | grep -Ei '\.(zip|tgz|tar\.gz)$' | sort)

[ "${#ARCHIVES[@]}" -gt 0 ] || die "в $SRC не найдено архивов (.zip/.tgz/.tar.gz)"

log "архивов найдено: ${#ARCHIVES[@]}"

# ---------- PHASE 1: распаковка ----------
log "=== PHASE 1: распаковка архивов"
for z in "${ARCHIVES[@]}"; do
  if grep -qxF "$z" "$DONE" 2>/dev/null; then
    log "skip: $z (уже распакован)"
    continue
  fi

  log "archive: $z"

  # Сколько нужно места: архив + распакованное (примерно x2.5).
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

  # Если архив уже скачан (остался от прошлого запуска) — не качаем заново.
  have=0
  [ -f "$WORK/$z" ] && have=$(stat -c%s "$WORK/$z" 2>/dev/null || echo 0)
  if [ "$size" -gt 0 ] && [ "$have" = "$size" ]; then
    log "  архив уже скачан, пропускаю загрузку"
  else
    rm -rf "$WORK/x" "$WORK/$z"
    if ! rclone copy "$SRC/$z" "$WORK" \
          --retries 20 --low-level-retries 50 \
          --stats 15s --stats-one-line; then
      log "!! не удалось скачать: $z"
      exit 1
    fi
  fi

  # Если распакованное осталось от прошлого запуска — не распаковываем заново.
  # Маркер .current защищает от путаницы: папка x принадлежит конкретному архиву.
  if [ "$(cat "$WORK/.current" 2>/dev/null)" = "$z" ] \
     && [ -n "$(find "$WORK/x" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    log "  уже распаковано, пропускаю 7z"
  else
    rm -rf "$WORK/x"
    mkdir -p "$WORK/x"
    printf '%s\n' "$z" > "$WORK/.current"
    log "  распаковка..."
    case "${z,,}" in
      *.zip)
        7z x -y -bso0 -bsp0 -o"$WORK/x" "$WORK/$z" >/dev/null 2>&1
        rc=$?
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
      exit 1
    fi
    if [ -z "$(find "$WORK/x" -mindepth 1 -print -quit 2>/dev/null)" ]; then
      log "!! архив распаковался в пустоту: $z"
      exit 1
    fi
  fi

  embed_metadata "$WORK/x"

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

  echo "$z" >> "$DONE"
  log "ok: $z"
  rm -rf "$WORK/x" "$WORK/$z" "$WORK/.current"
done

# ---------- PHASE 2: одиночные файлы ----------
# Google кладёт в корень Takeout отдельные .MOV/.wav, не входящие в архивы.
# Их надо ПЕРЕНЕСТИ (moveto), а не копировать: так не тратится трафик.
log "=== PHASE 2: одиночные файлы (.mov/.wav)"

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
    log "skip: $f (уже перенесён)"
    continue
  fi
  if rclone lsf "$DESTP" --files-only 2>/dev/null | grep -qxF "$f"; then
    log "уже в приёмнике: $f"
  else
    log "move: $f"
    if ! rclone moveto "$SRC/$f" "$DESTP/$f" \
          --retries 20 --low-level-retries 50 \
          --stats 15s --stats-one-line; then
      log "!! не удалось перенести: $f"
      exit 1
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

log "=== готово"
