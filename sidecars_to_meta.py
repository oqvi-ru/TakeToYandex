#!/usr/bin/env python3
"""Раскладывает JSON-сайдкары Takeout в отдельную папку metadata.

Используется из 02-extract.sh в режиме одного прохода (--single-pass):

  python3 sidecars_to_meta.py <дерево> [<имя-папки>]

Режим одного прохода не встраивает метаданные в файлы: для этого нужен общий
индекс сайдкаров со всех архивов, то есть второе скачивание. Вместо этого
сайдкары сохраняются как есть — в подпапке metadata рядом с медиафайлами:

  Takeout/Google Фото/Фото 2025 г/IMG_1.jpg
  Takeout/metadata/Google Фото/Фото 2025 г/IMG_1.jpg.json

Структура папок внутри metadata повторяет структуру Takeout, поэтому
сайдкар всегда можно найти рядом с его файлом.

Пользовательские JSON (не названные как медиафайл) остаются на месте:
это обычные файлы пользователя, а не метаданные.
"""

import os
import sys

IMAGE_EXT = {'.jpg', '.jpeg', '.heic', '.heif', '.png', '.tif', '.tiff',
             '.dng', '.webp', '.gif'}
VIDEO_EXT = {'.mp4', '.mov', '.m4v', '.3gp', '.avi', '.mkv', '.webm'}


def is_sidecar(name):
    """Сайдкар — JSON, названный как медиафайл.

    Google использует два варианта имени:
      <медиа>.json
      <медиа>.supplemental-metadata.json

    Проверяем только имя, содержимое не читаем: битый JSON — всё равно
    сайдкар, и его надо сохранить, а не заливать рядом с фото.
    """
    low = name.lower()
    if low.endswith('.supplemental-metadata.json'):
        return True
    if not low.endswith('.json'):
        return False
    ext = os.path.splitext(name[:-5])[1].lower()
    return ext in IMAGE_EXT or ext in VIDEO_EXT


def main():
    if len(sys.argv) < 2:
        sys.exit('использование: sidecars_to_meta.py <дерево> [<имя-папки>]')

    root = sys.argv[1]
    meta_name = sys.argv[2] if len(sys.argv) > 2 else 'metadata'
    if not os.path.isdir(root):
        sys.exit('нет папки: ' + root)

    # Takeout обычно лежит первым уровнем дерева; metadata кладём внутрь него.
    base = os.path.join(root, 'Takeout')
    if not os.path.isdir(base):
        base = root
    meta_root = os.path.abspath(os.path.join(base, meta_name))

    moved = 0
    kept = 0

    for dirpath, dirnames, filenames in os.walk(base):
        if os.path.abspath(dirpath) == meta_root:
            dirnames[:] = []
            continue
        dirnames[:] = [
            d for d in dirnames
            if os.path.abspath(os.path.join(dirpath, d)) != meta_root
        ]

        for name in filenames:
            if not name.lower().endswith('.json'):
                continue
            src = os.path.join(dirpath, name)
            if not is_sidecar(name):
                kept += 1
                continue
            rel = os.path.relpath(src, base)
            dst = os.path.join(meta_root, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            os.replace(src, dst)
            moved += 1

    print('  JSON-сайдкаров в %s: %d' % (meta_name, moved))
    if kept:
        print('  пользовательских JSON оставлено в дереве: %d' % kept)
    if not moved and not kept:
        print('  JSON в архиве нет')


if __name__ == '__main__':
    main()
