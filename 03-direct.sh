#!/usr/bin/env bash
#
# 03-direct.sh — прямой режим: Google → сервер → Яндекс.
#
# Берёт архивы прямо из Google Диска, распаковывает их на сервере, встраивает
# метаданные и заливает готовые файлы на Яндекс.Диск. Копия архивов на
# Яндекс.Диске НЕ создаётся: после обработки локальный архив удаляется.
#
# Это режим для тех, кому не нужна страховка в виде 400 ГБ .zip на Яндексе.
# Минус: каждый архив скачивается из Google дважды (сначала ради JSON-сайдкаров,
# потом целиком), потому что Google может разложить сайдкары по разным частям
# экспорта. Зато на Яндекс попадают только фото/видео/файлы с метаданными.
#
# Использование:
#   bash 03-direct.sh                # полный цикл
#   bash 03-direct.sh --dedupe       # + показать дубли
#   bash 03-direct.sh --no-embed     # без встраивания метаданных
#
# Все флаги 02-extract.sh поддерживаются и передаются ему как есть.
#
# Переменные окружения:
#   SRC   источник (по умолчанию gdrive:Takeout)
#   DST   приёмник (по умолчанию yandex:GoogleTakeout)
#   WORK  локальная рабочая папка (по умолчанию /srv/takeout)
#   LOG   файл лога (по умолчанию ~/takeout-direct.log)
#
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXTRACT="${EXTRACT:-$HERE/02-extract.sh}"

export SRC="${SRC:-gdrive:Takeout}"
export DST="${DST:-yandex:GoogleTakeout}"
export WORK="${WORK:-/srv/takeout}"
export LOG="${LOG:-$HOME/takeout-direct.log}"

# В прямом режиме источник — Google. Одиночные .MOV/.wav копируем, а не
# переносим: чистить Google должен только 04-clean-gdrive.sh, осознанно.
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

echo "=== Oqvi TakeToYandex: прямой режим (без копии архивов на Яндексе)"
echo "    Google: $SRC"
echo "    Яндекс: $DST"
echo "    архив на Яндексе не сохраняется"
echo

exec bash "$EXTRACT" "$@"
