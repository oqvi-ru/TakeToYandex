#!/usr/bin/env python3
"""Разбор JSON на Яндекс.Диске: сайдкары, сироты и пользовательские файлы.

Сайдкар Google Takeout называется как медиафайл:

  <медиа>.json
  <медиа>.supplemental-metadata.json

Скрипт получает список файлов через rclone и делит все .json на три группы:

  sidecars  — сайдкар, рядом с которым есть медиафайл; такие можно удалить;
  orphans   — похож на сайдкар, но медиафайла нет; не трогаем;
  user      — обычные пользовательские JSON; не трогаем.

По умолчанию ничего не удаляет: только пишет списки и показывает счётчики.
Удаление — с флагом --delete.
"""

import argparse
import os
import subprocess
import sys

IMAGE_EXT = {'.jpg', '.jpeg', '.heic', '.heif', '.png', '.tif', '.tiff',
             '.dng', '.webp', '.gif'}
VIDEO_EXT = {'.mp4', '.mov', '.m4v', '.3gp', '.avi', '.mkv', '.webm'}
MEDIA_EXT = IMAGE_EXT | VIDEO_EXT

SUFFIX = '.supplemental-metadata.json'


def list_remote(remote):
    """Возвращает пути всех файлов на remote (относительно его корня)."""
    cmd = ['rclone', 'lsf', remote, '-R', '--files-only']
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        sys.exit('rclone lsf не сработал: %s' % proc.stderr.strip())
    return [line for line in proc.stdout.splitlines() if line]


def classify(paths):
    """Делит все .json на сайдкары, сироты и пользовательские файлы."""
    files = set(paths)
    sidecars, orphans, user = [], [], []

    for path in paths:
        if not path.lower().endswith('.json'):
            continue

        low = path.lower()
        if low.endswith(SUFFIX):
            media = path[:-len(SUFFIX)]
            looks_like_sidecar = True
        else:
            media = path[:-5]  # без .json
            looks_like_sidecar = (
                os.path.splitext(media)[1].lower() in MEDIA_EXT)

        if not looks_like_sidecar:
            user.append(path)
        elif media in files:
            sidecars.append(path)
        else:
            orphans.append(path)

    return sidecars, orphans, user


def write_list(path, items):
    with open(path, 'w', encoding='utf-8') as f:
        for item in items:
            f.write(item + '\n')


def show(name, items, limit=10):
    print('\n%s: %d' % (name, len(items)))
    for item in items[:limit]:
        print('  ' + item)
    if len(items) > limit:
        print('  ...')


def main():
    ap = argparse.ArgumentParser(
        description='Найти JSON-сайдкары на Яндекс.Диске, не трогая '
                    'пользовательские JSON.')
    ap.add_argument('--remote', default='yandex:GoogleTakeout',
                    help='remote и папка, по умолчанию yandex:GoogleTakeout')
    ap.add_argument('--work', default='/tmp',
                    help='куда писать списки, по умолчанию /tmp')
    ap.add_argument('--delete', action='store_true',
                    help='удалить найденные сайдкары (по умолчанию только показать)')
    args = ap.parse_args()

    print('читаю список файлов из %s ...' % args.remote)
    paths = list_remote(args.remote)
    sidecars, orphans, user = classify(paths)

    names = {
        'sidecars': os.path.join(args.work, 'takeout-sidecars.txt'),
        'orphans': os.path.join(args.work, 'takeout-orphans.txt'),
        'user': os.path.join(args.work, 'takeout-user-json.txt'),
    }
    write_list(names['sidecars'], sidecars)
    write_list(names['orphans'], orphans)
    write_list(names['user'], user)

    print('\nвсего файлов: %d' % len(paths))
    show('сайдкары с найденным медиа', sidecars)
    show('сироты (медиа не найден)', orphans)
    show('пользовательские JSON', user)

    print('\nсписки:')
    for key, name in names.items():
        print('  %-9s %s' % (key + ':', name))

    if not args.delete:
        print('\nничего не удалено. Проверь списки и запусти с --delete.')
        return

    if not sidecars:
        print('\nсайдкаров нет, удалять нечего.')
        return

    print('\nудаляю %d сайдкаров из %s ...' % (len(sidecars), args.remote))
    proc = subprocess.run(
        ['rclone', 'delete', args.remote,
         '--files-from', names['sidecars'], '--stats', '10s'])
    sys.exit(proc.returncode)


if __name__ == '__main__':
    main()
