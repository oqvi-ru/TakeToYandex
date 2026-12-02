#!/usr/bin/env bash
#
# run.sh — одна команда для запуска и перезапуска миграции.
#
#   bash run.sh                 # обновить скрипт и запустить в screen
#   bash run.sh --fg            # то же, но в текущем терминале (без screen)
#   bash run.sh --reset         # начать с нуля: удалить yandex:GoogleTakeout
#   bash run.sh --reset --force # то же без вопроса-подтверждения
#   bash run.sh --no-update     # не скачивать свежую версию с GitHub
#
# Скрипт сам:
#   1. убивает старые процессы (02-extract.sh и его rclone);
#   2. скачивает актуальный 02-extract.sh из репозитория;
#   3. при --reset чистит приёмник и маркеры;
#   4. запускает всё в screen (или в текущем терминале с --fg).
#
set -uo pipefail

RAW="${RAW:-https://raw.githubusercontent.com/oqvi-ru/TakeToYandex/main}"
DIR="${DIR:-/root}"
WORK="${WORK:-/srv/takeout}"
SESSION="${SESSION:-extract}"

FG=0
RESET=0
FORCE=0
UPDATE=1

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

for a in "$@"; do
  case "$a" in
    --fg)        FG=1 ;;
    --reset)     RESET=1 ;;
    --force)     FORCE=1 ;;
    --no-update) UPDATE=0 ;;
    -h|--help)   usage; exit 0 ;;
    *) echo "неизвестный аргумент: $a (см. --help)" >&2; exit 2 ;;
  esac
done

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

say "1/4 останавливаю старые процессы"
pkill -f '02-extract.sh' 2>/dev/null || true
pkill -f "rclone copy $WORK" 2>/dev/null || true
pkill -f 'rclone copy yandex:Takeout' 2>/dev/null || true
sleep 1
left=$(pgrep -af '02-extract.sh|rclone copy' || true)
if [ -n "$left" ]; then
  echo "$left"
  echo "!! процессы всё ещё живы, попробуй ещё раз или убей вручную"
  exit 1
fi
echo "чисто"

if [ "$UPDATE" -eq 1 ]; then
  say "2/4 обновляю 02-extract.sh"
  if curl -fsSL "$RAW/02-extract.sh" -o "$DIR/02-extract.sh"; then
    chmod +x "$DIR/02-extract.sh"
    if bash -n "$DIR/02-extract.sh"; then
      echo "обновлено: $DIR/02-extract.sh"
    else
      echo "!! синтаксис битый — не запускаю"
      exit 1
    fi
  else
    echo "!! не смог скачать обновление (нет сети?) — использую то, что есть"
  fi
else
  say "2/4 обновление пропущено (--no-update)"
fi

if [ ! -f "$DIR/02-extract.sh" ]; then
  echo "!! нет $DIR/02-extract.sh — скачай его из репозитория"
  exit 1
fi

if [ "$RESET" -eq 1 ]; then
  if [ "$FORCE" -ne 1 ] && [ -t 0 ]; then
    printf 'Удалить yandex:GoogleTakeout и все маркеры, начать с нуля? [y/N] '
    read -r ans
    case "$ans" in
      y|Y|yes|YES) ;;
      *) echo "отмена"; exit 1 ;;
    esac
  fi
  say "3/4 чищу приёмник и состояние"
  rclone purge yandex:GoogleTakeout 2>/dev/null || true
  rm -f "$HOME/.takeout-done" "$HOME/.takeout-harvested" "$HOME/.takeout-loose"
  rm -rf "$WORK/x" "$WORK/.current"
  echo "готово"
else
  say "3/4 состояние сохраняю — продолжу с места остановки"
fi

say "4/4 запускаю"

if [ "$FG" -eq 1 ]; then
  exec bash "$DIR/02-extract.sh"
fi

if ! command -v screen >/dev/null 2>&1; then
  echo "screen не установлен — запускаю в текущем терминале"
  exec bash "$DIR/02-extract.sh"
fi

# Старую сессию закрываем, чтобы точно стартовать заново.
screen -S "$SESSION" -X quit 2>/dev/null || true
screen -wipe >/dev/null 2>&1 || true

INNER="
clear
printf '\033[1;36m%s\033[0m\n' '════════════════════════════════════════════════════════════'
printf '%s\n' '  Ты внутри screen-сессии: $SESSION'
printf '%s\n' '  Отцепиться (процесс продолжит работать): Ctrl+A, затем D'
printf '%s\n' '  Вернуться сюда позже: screen -r $SESSION'
printf '%s\n' '  Прокрутка истории: Ctrl+A, затем [   (выход — q)'
printf '\033[1;36m%s\033[0m\n' '════════════════════════════════════════════════════════════'
echo
bash '$DIR/02-extract.sh'
echo
echo '=== завершено. Enter — закрыть окно'
read
"

screen -S "$SESSION" bash -c "$INNER"
