#!/usr/bin/env bash
#
# lib.sh — общие проверки для скриптов Oqvi TakeToYandex.
#
# Подключается из скриптов рядом:
#
#   SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
#   . "$SCRIPT_DIR/lib.sh"
#
# Здесь одна проверка, но именно она спасает от самой дорогой ошибки:
# старый rclone заливает на Яндекс в 10–15 раз медленнее.

# Версия rclone без префикса v: "1.76.1", "1.60.1-DEV".
rclone_version() {
  rclone version 2>/dev/null | awk 'NR==1 {print $2; exit}'
}

# Требует rclone 1.68 или новее.
#
# В 1.68 появилась опция --yandex-spoof-ua (включена по умолчанию). Без неё
# Яндекс считает клиента неофициальным и режет скорость заливки до
# ~0.2 МБ/с вместо десятков МБ/с.
#
# Обойти проверку: ALLOW_OLD_RCLONE=1
check_rclone_version() {
  local v major minor
  v=$(rclone_version)
  v=${v#v}
  major=${v%%.*}
  minor=${v#*.}
  minor=${minor%%.*}

  case "${major}${minor}" in
    ''|*[!0-9]*)
      echo "!! не удалось определить версию rclone (вывод: '$v')" >&2
      return 0
      ;;
  esac

  if [ "$major" -lt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -lt 68 ]; }; then
    cat >&2 <<EOF
!! rclone $v слишком старый: нужен 1.68 или новее.

   В версиях до 1.68 нет опции --yandex-spoof-ua. Без неё Яндекс считает
   клиента неофициальным и режет скорость заливки до ~0.2 МБ/с вместо
   десятков МБ/с.

   Проверить:   rclone version | head -1
   Обновить:    curl https://rclone.org/install.sh | sudo bash
   Подробнее:   docs/setup.md, раздел «rclone — отдельно и свежий»

EOF
    if [ "${ALLOW_OLD_RCLONE:-0}" = "1" ]; then
      echo "   продолжаю: ALLOW_OLD_RCLONE=1" >&2
      return 0
    fi
    echo "   Если всё равно хочешь продолжить: ALLOW_OLD_RCLONE=1" >&2
    return 1
  fi
  return 0
}

# Человекочитаемый размер: 1.9 ТиБ, 812 МиБ, 0 Б.
human_bytes() {
  awk -v b="${1:-0}" 'BEGIN {
    split("Б КиБ МиБ ГиБ ТиБ", u, " ")
    i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    if (i == 1) printf "%d %s\n", b, u[i]
    else printf "%.1f %s\n", b, u[i]
  }'
}

# Суммарный размер пути в байтах (для локальной папки — du, для remote — rclone).
rclone_size_bytes() {
  local p="$1"
  if [ -d "$p" ]; then
    du -sk "$p" 2>/dev/null | awk '{ printf "%.0f\n", $1 * 1024 }'
  else
    rclone size "$p" --fast-list --json 2>/dev/null \
      | sed -n 's/.*"bytes"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p'
  fi
}

# Свободно на remote в байтах. Пусто, если remote не умеет about.
rclone_about_free() {
  rclone about "$1" 2>/dev/null | awk '
    /^Free:/ {
      v = $2 + 0; u = $3; m = 1
      if (u == "KiB") m = 1024
      else if (u == "MiB") m = 1048576
      else if (u == "GiB") m = 1073741824
      else if (u == "TiB") m = 1099511627776
      printf "%.0f\n", v * m
      exit
    }'
}

# Путь доступен и токен живой?
check_remote_alive() {
  local what="$1" path="$2"
  if rclone lsf "$path" --max-depth 1 >/dev/null 2>&1; then
    return 0
  fi
  cat >&2 <<EOF
!! $what недоступен: $path

   Проверь конфиг и токены:
     rclone lsf "$path"

   Если токен истёк — перевыпусти его и обнови remote (см. docs/setup.md).

EOF
  return 1
}

# Хватит ли места на приёмнике под то, что собираемся перенести.
#
# Считаем, что распакованное занимает примерно столько же, сколько архивы,
# и просим запас (по умолчанию 10%).
#
# Обойти проверку: ALLOW_LOW_SPACE=1
check_dst_space() {
  local src="$1" dst="$2" pct="${3:-10}" need free remote

  case "$dst" in
    *:*) ;;
    *) return 0 ;;                      # локальный приёмник — не проверяем
  esac
  remote="${dst%%:*}:"

  free=$(rclone_about_free "$remote")
  if [ -z "$free" ]; then
    echo "  квота $remote недоступна — проверку места пропускаю"
    return 0
  fi

  need=$(rclone_size_bytes "$src")
  case "${need:-}" in
    ''|*[!0-9]*) return 0 ;;            # размер не узнали — не мешаем работать
  esac
  [ "$need" -gt 0 ] || return 0

  if [ "$free" -lt $(( need + need * pct / 100 )) ]; then
    cat >&2 <<EOF
!! на $remote свободно $(human_bytes "$free"), а перенести нужно ~$(human_bytes "$need")

   Освободи место или проверь квоту:
     rclone about $remote

   Обойти проверку: ALLOW_LOW_SPACE=1

EOF
    [ "${ALLOW_LOW_SPACE:-0}" = "1" ] || return 1
    echo "   продолжаю: ALLOW_LOW_SPACE=1" >&2
    return 0
  fi

  echo "  место на $remote свободно $(human_bytes "$free"), нужно ~$(human_bytes "$need") — хватает"
  return 0
}
