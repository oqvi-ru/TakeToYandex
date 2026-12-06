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
EMBED_PY="$WORK/.embed.py"
EXTRACT_LONG_PY="$WORK/.extract_long.py"

UP_TRANSFERS="${UP_TRANSFERS:-4}"        # параллельных заливок (Яндекс не любит много)
UP_CHECKERS="${UP_CHECKERS:-4}"          # параллельных проверок при заливке
TPSLIMIT="${TPSLIMIT:-8}"                # лимит запросов в секунду к Яндекс.Диску
DL_STREAMS="${DL_STREAMS:-4}"            # потоков на скачивание одного большого файла
DL_CUTOFF="${DL_CUTOFF:-64M}"            # с какого размера включать многопоточность

EMBED="${EMBED:-1}"                      # 1 — встраивать метаданные в файлы
LOOSE_MODE="${LOOSE_MODE:-move}"         # move — перенести .MOV/.wav, copy — скопировать
SKIP_HARVEST="${SKIP_HARVEST:-0}"        # 1 — не собирать сайдкары (индекс уже готов)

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

if [ "$EMBED" -eq 1 ]; then
  command -v exiftool >/dev/null 2>&1 \
    || die "exiftool не установлен: apt install libimage-exiftool-perl (или запусти с --no-embed)"
  command -v python3 >/dev/null 2>&1 \
    || die "python3 не установлен: apt install python3 (или запусти с --no-embed)"
fi

mkdir -p "$WORK" "$META" || die "не удалось создать $WORK"
touch "$DONE" "$HARVESTED" "$LOOSE"

log "свободное место в $WORK:"
df -h "$WORK" | tail -1

# ---------- помощник: сайдкары и встраивание ----------
if [ "$EMBED" -eq 1 ]; then
  cat > "$EMBED_PY" <<'PY'
import datetime
import json
import os
import shutil
import sys

mode, root, meta = sys.argv[1], sys.argv[2], sys.argv[3]

IMAGE_EXT = {'.jpg', '.jpeg', '.heic', '.heif', '.png', '.tif', '.tiff',
             '.dng', '.webp', '.gif'}
VIDEO_EXT = {'.mp4', '.mov', '.m4v', '.3gp', '.avi', '.mkv', '.webm'}


def read_json(path):
    try:
        with open(path, 'r', encoding='utf-8', errors='replace') as f:
            return json.load(f)
    except Exception:
        return None


def is_sidecar(path, data):
    if path.endswith('.supplemental-metadata.json'):
        return True
    if not isinstance(data, dict):
        return False
    return (('photoTakenTime' in data or 'creationTime' in data)
            and ('title' in data or 'url' in data))


def harvest():
    """Копирует сайдкары из распакованного дерева в общий индекс."""
    listed = sys.argv[4]
    n = 0
    out = []
    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            if not name.lower().endswith('.json'):
                continue
            p = os.path.join(dirpath, name)
            data = read_json(p)
            if not is_sidecar(p, data):
                continue
            rel = os.path.relpath(p, root)
            dst = os.path.join(meta, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if not os.path.exists(dst):
                shutil.copy2(p, dst)
            out.append(p)
            n += 1
    with open(listed, 'w', encoding='utf-8') as f:
        for p in out:
            f.write(p + '\n')
    print('  сайдкаров найдено: %d' % n)


def exif_time(ts):
    try:
        t = float(ts)
    except (TypeError, ValueError):
        return None
    if t <= 0:
        return None
    return datetime.datetime.fromtimestamp(
        t, datetime.timezone.utc).strftime('%Y:%m:%d %H:%M:%S')


def embed():
    """Собирает задания для exiftool по индексу сайдкаров."""
    args_out = sys.argv[4]
    args = []
    embedded = 0

    for dirpath, _dirnames, filenames in os.walk(root):
        for name in filenames:
            if name.lower().endswith('.json'):
                continue
            media = os.path.join(dirpath, name)
            ext = os.path.splitext(name)[1].lower()
            is_image = ext in IMAGE_EXT
            is_video = ext in VIDEO_EXT
            if not (is_image or is_video):
                continue

            rel = os.path.relpath(media, root)
            side = None
            for cand in (rel + '.json', rel + '.supplemental-metadata.json'):
                p = os.path.join(meta, cand)
                if os.path.isfile(p):
                    side = p
                    break
            if not side:
                continue

            data = read_json(side)
            if not isinstance(data, dict):
                continue

            ts = None
            for key in ('photoTakenTime', 'creationTime', 'takenTime'):
                v = data.get(key)
                if isinstance(v, dict) and v.get('timestamp'):
                    ts = v['timestamp']
                    break

            if ts:
                try:
                    t = float(ts)
                    os.utime(media, (t, t))
                except Exception:
                    pass

            lines = []
            stamp = exif_time(ts)
            if stamp:
                if is_image:
                    lines.append('-DateTimeOriginal=' + stamp)
                lines.append('-CreateDate=' + stamp)
                lines.append('-ModifyDate=' + stamp)

            if is_image:
                geo = data.get('geoDataExif') or data.get('geoData')
                if isinstance(geo, dict):
                    try:
                        lat = float(geo.get('latitude') or 0)
                        lon = float(geo.get('longitude') or 0)
                    except (TypeError, ValueError):
                        lat = lon = 0.0
                    if abs(lat) > 0.0001 or abs(lon) > 0.0001:
                        lines.append('-GPSLatitude=%.8f' % abs(lat))
                        lines.append('-GPSLatitudeRef=' + ('N' if lat >= 0 else 'S'))
                        lines.append('-GPSLongitude=%.8f' % abs(lon))
                        lines.append('-GPSLongitudeRef=' + ('E' if lon >= 0 else 'W'))

                desc = data.get('description')
                if isinstance(desc, str) and desc.strip():
                    one = ' '.join(desc.split())
                    lines.append('-ImageDescription=' + one)
                    lines.append('-XMP:Description=' + one)

            if not lines:
                continue

            args.append(media)
            args.extend(lines)
            args.append('-execute')
            embedded += 1

    with open(args_out, 'w', encoding='utf-8') as f:
        if args:
            f.write('\n'.join(args) + '\n')

    print('  метаданные: файлов %d' % embedded)


if mode == 'harvest':
    harvest()
elif mode == 'embed':
    embed()
else:
    sys.exit('неизвестный режим: ' + mode)
PY
fi

# ---------- помощник: слишком длинные имена ----------
# ext4 не даёт создать компонент пути длиннее 255 байт. Google Takeout
# иногда кладёт в архив mp3 с названием на 300+ байт. 7z на таком файле
# падает с кодом 2, хотя остальные файлы извлекает. Этот помощник
# достаёт только такие файлы и укорачивает имя, сохраняя расширение.
cat > "$EXTRACT_LONG_PY" <<'PY'
import os
import shutil
import sys
import time
import zipfile

arch, root, meta, mapout = sys.argv[1:5]
LIMIT = 240


def fit(name):
    base, ext = os.path.splitext(name)
    ext_b = ext.encode('utf-8')
    limit = LIMIT - len(ext_b)
    if limit < 20:
        limit = 20
    b = base.encode('utf-8')
    if len(b) > limit:
        b = b[:limit]
        while b:
            try:
                b.decode('utf-8')
                break
            except UnicodeDecodeError:
                b = b[:-1]
        base = b.decode('utf-8', 'ignore')
    return base + ext


def unique(path):
    if not os.path.exists(path):
        return path
    base, ext = os.path.splitext(path)
    i = 1
    while True:
        cand = '%s-%d%s' % (base, i, ext)
        if not os.path.exists(cand):
            return cand
        i += 1


n = 0
errors = 0
with zipfile.ZipFile(arch) as z:
    for info in z.infolist():
        if info.is_dir():
            continue
        rel = info.filename.replace('\\', '/')
        parts = rel.split('/')
        if len(parts[-1].encode('utf-8')) <= 255:
            continue
        if os.path.exists(os.path.join(root, rel)):
            continue
        try:
            new_name = fit(parts[-1])
            dst = unique(os.path.join(root, *parts[:-1], new_name))
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with z.open(info) as src, open(dst, 'wb') as out:
                shutil.copyfileobj(src, out)
            try:
                ts = time.mktime(info.date_time + (0, 0, -1))
                os.utime(dst, (ts, ts))
            except Exception:
                pass
            new_rel = os.path.relpath(dst, root)
            with open(mapout, 'a', encoding='utf-8') as f:
                f.write(rel + '\t' + new_rel + '\n')
            # Если у файла был сайдкар, кладём его копию под новым именем,
            # чтобы встраивание метаданных всё равно его нашло.
            for suf in ('.json', '.supplemental-metadata.json'):
                src_side = os.path.join(meta, rel + suf)
                dst_side = os.path.join(meta, new_rel + suf)
                if os.path.isfile(src_side) and not os.path.exists(dst_side):
                    os.makedirs(os.path.dirname(dst_side), exist_ok=True)
                    shutil.copy2(src_side, dst_side)
            n += 1
        except Exception as e:
            print('  !! длинное имя не извлеклось: %s: %s' % (rel, e))
            errors += 1

print('  длинных имён извлечено: %d' % n)
if errors:
    sys.exit(1)
PY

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
  log "=== PHASE A пропущен (--no-embed)"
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

  if [ "$EMBED" -eq 1 ]; then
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
