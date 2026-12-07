"""Разбор JSON-сайдкаров Google Takeout и подготовка метаданных.

Используется из 02-extract.sh:

  python3 embed.py harvest <дерево> <индекс> <список-сайдкаров>
  python3 embed.py embed   <дерево> <индекс> <аргументы-exiftool>

harvest складывает сайдкары в общий индекс, embed собирает аргументы
для exiftool по файлам распакованного дерева.
"""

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


def is_sidecar(path):
    """Сайдкар — JSON, названный как медиафайл.

    Google использует два варианта имени:
      <медиа>.json
      <медиа>.supplemental-metadata.json

    Проверяем только имя. Содержимое может быть битым или непривычным,
    но это всё равно сайдкар: его место в индексе, а не на Яндекс.Диске.
    Пользовательские JSON (например, metadata.json из NotebookLM) под
    это правило не попадают и остаются в дереве.
    """
    low = path.lower()
    if low.endswith('.supplemental-metadata.json'):
        return True
    if not low.endswith('.json'):
        return False
    ext = os.path.splitext(path[:-5])[1].lower()
    return ext in IMAGE_EXT or ext in VIDEO_EXT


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
            if not is_sidecar(p):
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
