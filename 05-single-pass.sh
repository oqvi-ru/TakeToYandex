#!/usr/bin/env bash
#
# 05-single-pass.sh — прямой режим в один проход: Google → сервер → Яндекс.
#
# Отличие от действия 4 (03-direct.sh):
#
#   действие 4  качает каждый архив ДВАЖДЫ: сначала ради JSON-сайдкаров,
#               потом целиком, и встраивает метаданные в файлы через exiftool.
#               Так даты, GPS и описания попадают внутрь фото.
#
#   действие 5  качает каждый архив ОДИН раз. Метаданные не встраиваются,
#               JSON-сайдкары сохраняются как есть — в отдельной папке
#               Takeout/metadata (структура папок повторяет Takeout).
#
# Когда это нужно: когда важнее скорость и трафик, чем «правильные» даты
# внутри файлов. Год и альбом всё равно видны по папкам, а сами метаданные
# никуда не деваются — лежат рядом, в metadata.
#
# Использование:
#   bash 05-single-pass.sh                # полный цикл
#   bash 05-single-pass.sh --dedupe       # + показать дубли
#
# Переменные окружения:
#   SRC       источник (по умолчанию gdrive:Takeout)
#   DST       приёмник (по умолчанию yandex:GoogleTakeout)
#   WORK      локальная рабочая папка (по умолчанию /srv/takeout)
#   LOG       файл лога (по умолчанию ~/takeout-single-pass.log)
#   META_DIR  имя папки для JSON (по умолчанию metadata)
#
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXTRACT="${EXTRACT:-$HERE/02-extract.sh}"

export SRC="${SRC:-gdrive:Takeout}"
export DST="${DST:-yandex:GoogleTakeout}"
export WORK="${WORK:-/srv/takeout}"
export LOG="${LOG:-$HOME/takeout-single-pass.log}"
export META_DIR="${META_DIR:-metadata}"

# Источник — Google, поэтому одиночные .MOV/.wav копируем, а не переносим:
# чистить Google должен только 04-clean-gdrive.sh, осознанно.
export LOOSE_MODE="${LOOSE_MODE:-copy}"

if [ ! -f "$EXTRACT" ]; then
  echo "!! рядом нет 02-extract.sh ($EXTRACT)" >&2
  echo "   скачай оба скрипта из репозитория или запусти run.sh" >&2
  exit 1
fi

if ! command -v rclone >/dev/null 2>&1; then
  echo "!! rclone не установлен (см. README)" >&2
  exit 1
fi

if ! rclone listremotes 2>/dev/null | grep -qx 'gdrive:'; then
  echo "!! нет remote 'gdrive' в конфиге rclone (см. README)" >&2
  exit 1
fi

echo "=== Oqvi TakeToYandex: один проход (Google → Яндекс)"
echo "    Google: $SRC"
echo "    Яндекс: $DST"
echo "    JSON:   Takeout/$META_DIR"
echo "    метаданные в файлы не встраиваются"
echo

exec bash "$EXTRACT" --single-pass "$@"
