#!/usr/bin/env bash
#
# run.sh — меню и запуск Oqvi TakeToYandex.
#
#   bash run.sh              # показать меню
#   bash run.sh 1            # сразу действие 1 (скачать архивы в Яндекс)
#   bash run.sh 2            # сразу действие 2 (распаковать архивы с Яндекса)
#   bash run.sh 3            # сразу действие 3 (почистить Google Диск)
#   bash run.sh 4            # сразу действие 4 (Google → распаковать → Яндекс)
#   bash run.sh 0            # выход
#
# Модификаторы:
#   PARALLEL=N      обрабатывать N архивов одновременно (1–4, по умолчанию 1)
#   --fg            запустить в текущем терминале, без screen
#   --reset         перед действием 2/4 удалить yandex:GoogleTakeout и маркеры
#   --force         не спрашивать подтверждения при --reset
#   --yes           для действия 3 — удалить без вопроса
#   --no-update     не скачивать свежие скрипты с GitHub
#   --session NAME  имя screen-сессии (по умолчанию takeout)
#
# Репозиторий: https://github.com/oqvi-ru/TakeToYandex
#
set -uo pipefail

REPO="https://github.com/oqvi-ru/TakeToYandex"
RAW="${RAW:-https://raw.githubusercontent.com/oqvi-ru/TakeToYandex/main}"
DIR="${DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
WORK="${WORK:-/srv/takeout}"
SESSION="${SESSION:-takeout}"

SCRIPTS=(01-download.sh 02-extract.sh 03-direct.sh 04-clean-gdrive.sh)
PYFILES=(embed.py extract_long.py clean_sidecars.py)
LIBS=(lib.sh)                          # общие проверки, подключаются из скриптов

ACTION=""
FG=0
RESET=0
FORCE=0
YES=0
UPDATE=1
PASS=()

ACTION_NAMES=(
  [0]="выход"
  [1]="Скачать архивы из Google в Яндекс"
  [2]="Распаковать архивы с Яндекса"
  [3]="Почистить Google Диск от архивов Takeout"
  [4]="Google → распаковать → Яндекс (без копии архивов)"
)

usage() {
  awk 'NR==1 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "$0"
}

ORIG_ARGS=("$@")

while [ "$#" -gt 0 ]; do
  a="$1"
  case "$a" in
    0|1|2|3|4)     ACTION="$a" ;;
    --fg)          FG=1 ;;
    --reset)       RESET=1 ;;
    --force)       FORCE=1 ;;
    --yes|-y)      YES=1 ;;
    --no-update)   UPDATE=0 ;;
    --session)     shift; SESSION="${1:-takeout}" ;;
    --session=*)   SESSION="${a#*=}" ;;
    --dedupe|--no-embed|--skip-harvest) PASS+=("$a") ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "неизвестный аргумент: $a (см. --help)" >&2; exit 2 ;;
  esac
  shift
done

# ---------- оформление ----------
banner() {
  printf '\033[1;36m%s\033[0m\n' "============================================================"
  printf '\033[1m  Oqvi TakeToYandex\033[0m\n'
  printf '  Google Takeout → Яндекс.Диск\n'
  printf '  %s\n' "$REPO"
  printf '\033[1;36m%s\033[0m\n' "============================================================"
}

menu() {
  cat <<EOF

  1  Скачать архивы из Google в Яндекс
  2  Распаковать архивы с Яндекса
  3  Почистить Google Диск от архивов Takeout
  4  Google → распаковать → Яндекс (без копии архивов)

  0  Выход

EOF
}

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

confirm() {
  local prompt="$1"
  if [ "$FORCE" -eq 1 ] || [ "$YES" -eq 1 ]; then
    return 0
  fi
  if [ ! -t 0 ]; then
    echo "!! нет терминала для подтверждения (нужен --force или --yes)" >&2
    return 1
  fi
  printf '%s [y/N] ' "$prompt"
  read -r ans
  case "$ans" in
    y|Y|yes|YES) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- самообновление ----------
# Раньше run.sh качал 02-extract.sh, не зная про новые помощники, и падал на
# «нет embed.py». Теперь сначала обновляем себя и перезапускаемся, и только
# потом скачиваем остальное.
#
# В git-копии себя не трогаем: это рабочая копия разработчика.
self_update() {
  [ "$UPDATE" -eq 1 ] || return 0
  [ "${TAKEOUT_SELF_UPDATED:-0}" = "1" ] && return 0
  [ -d "$DIR/.git" ] && return 0

  local self tmp
  self="$DIR/$(basename "$0")"
  tmp="$DIR/.run.sh.new.$$"

  if ! curl -fsSL "$RAW/run.sh" -o "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    return 0
  fi

  if ! bash -n "$tmp" 2>/dev/null; then
    echo "  !! свежий run.sh с битым синтаксисом — остаюсь на текущем" >&2
    rm -f "$tmp"
    return 0
  fi

  if [ -f "$self" ] \
     && [ "$(wc -c <"$tmp" 2>/dev/null)" = "$(wc -c <"$self" 2>/dev/null)" ] \
     && cmp -s "$tmp" "$self" 2>/dev/null; then
    rm -f "$tmp"
    return 0
  fi

  say "run.sh обновился в репозитории — перезапускаюсь на новой версии"
  chmod +x "$tmp" 2>/dev/null || true
  if ! mv -f "$tmp" "$self" 2>/dev/null; then
    rm -f "$tmp"
    return 0
  fi
  TAKEOUT_SELF_UPDATED=1 exec bash "$self" ${ORIG_ARGS[@]+"${ORIG_ARGS[@]}"}
}

self_update

# ---------- выбор действия ----------
if [ -z "$ACTION" ]; then
  if [ ! -t 0 ]; then
    echo "!! нет терминала для меню. Укажи действие: bash run.sh 1|2|3|4" >&2
    exit 2
  fi
  banner
  while :; do
    menu
    printf 'Выбери пункт: '
    read -r choice
    case "$choice" in
      0|1|2|3|4) ACTION="$choice"; break ;;
      *) echo "нет такого пункта: $choice" ;;
    esac
  done
fi

if [ "$ACTION" = "0" ]; then
  echo "выход"
  exit 0
fi

# ---------- уже что-то запущено? ----------
RUN_PAT='(bash|/bin/bash) [^ ]*(01-download|02-extract|03-direct|04-clean-gdrive)\.sh'
running=$(ps -eo pid=,args= 2>/dev/null | grep -E "$RUN_PAT" || true)
if [ -n "$running" ]; then
  echo
  echo "Сейчас уже выполняется:"
  printf '%s\n' "$running" | sed 's/^/  /'
  if ! confirm "Остановить это и запустить выбранное действие?"; then
    echo "отмена"
    exit 1
  fi
  say "останавливаю старые процессы"
  pkill -f '(bash|/bin/bash) .*(01-download|02-extract|03-direct|04-clean-gdrive)\.sh' 2>/dev/null || true
  pkill -f "rclone .*${WORK}" 2>/dev/null || true
  pkill -f 'rclone .*yandex:Takeout' 2>/dev/null || true
  pkill -f 'rclone .*gdrive:Takeout' 2>/dev/null || true
  pkill -f 'rclone .*yandex:GoogleTakeout' 2>/dev/null || true
  sleep 1
  left=$(ps -eo pid=,args= 2>/dev/null | grep -E "$RUN_PAT" || true)
  if [ -n "$left" ]; then
    printf '%s\n' "$left" | sed 's/^/  /'
    echo "!! процессы всё ещё живы — убей вручную" >&2
    exit 1
  fi
  echo "чисто"
fi

# ---------- обновление скриптов ----------
if [ "$UPDATE" -eq 1 ]; then
  say "обновляю скрипты из репозитория"
  for s in "${SCRIPTS[@]}" "${PYFILES[@]}" "${LIBS[@]}"; do
    if curl -fsSL "$RAW/$s" -o "$DIR/$s" 2>/dev/null; then
      case "$s" in
        *.sh)
          chmod +x "$DIR/$s" 2>/dev/null || true
          if bash -n "$DIR/$s" 2>/dev/null; then
            echo "  ok: $s"
          else
            echo "  !! битый синтаксис: $s — останавливаюсь"
            exit 1
          fi
          ;;
        *.py)
          if command -v python3 >/dev/null 2>&1; then
            if python3 -c 'import ast,sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$DIR/$s" 2>/dev/null; then
              echo "  ok: $s"
            else
              echo "  !! битый синтаксис: $s — останавливаюсь"
              exit 1
            fi
          else
            echo "  ok: $s (python3 нет, проверка пропущена)"
          fi
          ;;
      esac
    else
      echo "  !! не скачался $s (нет сети?) — использую локальный"
    fi
  done
else
  say "обновление пропущено (--no-update)"
fi

for s in "${SCRIPTS[@]}" "${PYFILES[@]}" "${LIBS[@]}"; do
  if [ ! -f "$DIR/$s" ]; then
    echo "!! нет $DIR/$s — скачай скрипты из $REPO" >&2
    exit 1
  fi
done

# ---------- сброс приёмника ----------
if [ "$RESET" -eq 1 ]; then
  if ! confirm "Удалить yandex:GoogleTakeout и все маркеры, начать с нуля?"; then
    echo "отмена"
    exit 1
  fi
  say "чищу приёмник и состояние"
  rclone purge yandex:GoogleTakeout 2>/dev/null || true
  rm -f "$HOME/.takeout-done" "$HOME/.takeout-harvested" "$HOME/.takeout-loose"
  rm -rf "$WORK/x" "$WORK/.current" "$WORK"/p[0-9]*
  echo "готово"
fi

# ---------- сколько архивов одновременно ----------
# По умолчанию — по одному, как было с самого начала. Параллельность
# включается только осознанно: ответом на вопрос ниже или PARALLEL=2..4
# в окружении. Действия 2 и 4 качают и распаковывают архивы, поэтому
# спрашиваем только про них. Действие 3 ничего не распаковывает.
case "$ACTION" in
  2|4)
    if [ -z "${PARALLEL:-}" ] && [ -t 0 ]; then
      echo
      echo "Архивы можно обрабатывать по одному (как раньше) или параллельно."
      echo "Параллельно быстрее, но нужно больше места на диске и больше"
      echo "одновременных заливок на Яндекс."
      printf 'Сколько архивов одновременно? [1] '
      read -r n
      PARALLEL="${n:-1}"
    fi
    case "${PARALLEL:-1}" in
      1) PARALLEL=1 ;;
      2) PARALLEL=2 ;;
      3) PARALLEL=3 ;;
      4) PARALLEL=4 ;;
      *) echo "  не понял «${PARALLEL}» — беру 1 (по одному)"; PARALLEL=1 ;;
    esac
    export PARALLEL
    if [ "$PARALLEL" -gt 1 ]; then
      say "архивов одновременно: $PARALLEL"
    else
      say "архивы по одному (как раньше)"
    fi
    ;;
esac

# ---------- что запускаем ----------
case "$ACTION" in
  1) SCRIPT="01-download.sh"; ARGS=() ;;
  2) SCRIPT="02-extract.sh";  ARGS=(); [ "${#PASS[@]}" -gt 0 ] && ARGS=("${PASS[@]}") ;;
  3) SCRIPT="04-clean-gdrive.sh"; ARGS=(); [ "$YES" -eq 1 ] && ARGS+=(--yes) ;;
  4) SCRIPT="03-direct.sh";   ARGS=(); [ "${#PASS[@]}" -gt 0 ] && ARGS=("${PASS[@]}") ;;
esac

CMD="$(printf '%q' "$DIR/$SCRIPT")"
for a in ${ARGS[@]+"${ARGS[@]}"}; do
  CMD+=" $(printf '%q' "$a")"
done

ACTION_NAME="${ACTION_NAMES[$ACTION]}"
say "запускаю: $ACTION_NAME"

# Действие 3 короткое и интерактивное — ему screen не нужен.
if [ "$ACTION" = "3" ]; then
  exec bash "$DIR/$SCRIPT" ${ARGS[@]+"${ARGS[@]}"}
fi

if [ "$FG" -eq 1 ] || [ -n "${STY:-}" ]; then
  [ -n "${STY:-}" ] && echo "ты уже внутри screen — запускаю в текущем окне"
  exec bash "$DIR/$SCRIPT" ${ARGS[@]+"${ARGS[@]}"}
fi

if ! command -v screen >/dev/null 2>&1; then
  echo "screen не установлен — запускаю в текущем терминале"
  exec bash "$DIR/$SCRIPT" ${ARGS[@]+"${ARGS[@]}"}
fi

# Старую сессию с тем же именем закрываем, чтобы не путаться.
screen -S "$SESSION" -X quit 2>/dev/null || true
screen -wipe >/dev/null 2>&1 || true

INNER="
clear
printf '\033[1;36m============================================================\033[0m\n'
printf '\033[1m  Oqvi TakeToYandex\033[0m\n'
printf '  %s\n' '$REPO'
printf '\033[1;36m============================================================\033[0m\n'
printf '  Действие: %s\n' '$ACTION_NAME'
printf '  Экран:    %s\n' '$SESSION'
printf '  Отцепиться (процесс продолжит работать): Ctrl+A, затем D\n'
printf '  Вернуться сюда: screen -r %s\n' '$SESSION'
printf '  Прокрутка истории: Ctrl+A, затем [   (выход — q)\n'
printf '\033[1;36m============================================================\033[0m\n'
echo
bash $CMD
echo
echo '=== завершено. Enter — закрыть окно'
read
"

screen -S "$SESSION" bash -c "$INNER"
