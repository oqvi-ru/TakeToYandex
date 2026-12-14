# Установка и настройка

## 1. Зависимости

Ubuntu / Debian:

```bash
sudo apt update
sudo apt install -y p7zip-full jq screen libimage-exiftool-perl python3 curl unzip
```

Fedora / RHEL:

```bash
sudo dnf install -y p7zip jq screen perl-Image-ExifTool python3 curl unzip
```

### rclone — отдельно и свежий

**Не ставь rclone из пакетов дистрибутива.** В Ubuntu 24.04 пакет `rclone` — это
версия 1.60.1 (2022 год), в которой ещё нет `--yandex-spoof-ua`. Без этой опции
Яндекс считает клиента «неофициальным» и режет скорость загрузки до
~0.2–0.3 МБ/с. Нужна версия **1.68 или новее**.

```bash
curl https://rclone.org/install.sh | sudo bash
```

Или вручную, тем же результатом:

```bash
cd /tmp
curl -fsSLO https://downloads.rclone.org/rclone-current-linux-amd64.zip
unzip -oq rclone-current-linux-amd64.zip
sudo install -m 755 rclone-*-linux-amd64/rclone /usr/local/bin/rclone
rm -rf /tmp/rclone-*-linux-amd64*
```

Если старый rclone уже стоял из `apt`, убери пакет, чтобы `PATH` не находил его
раньше нового:

```bash
sudo apt remove -y rclone
hash -r
which rclone    # ожидаем /usr/local/bin/rclone
```

Проверка:

```bash
rclone version | head -1                              # 1.68+
rclone help backend yandex 2>&1 | grep -c spoof       # 1
7z i | head -1
jq --version
screen --version
exiftool -ver
python3 --version
```

Скрипты проверяют версию rclone сами и на старом не запускаются: смысла нет,
заливка будет в 10–15 раз медленнее. Если очень надо обойти —
`ALLOW_OLD_RCLONE=1`. Кроме rclone они проверяют, что remote'ы отвечают, а на
приёмнике хватает места (`ALLOW_LOW_SPACE=1` — обойти).

> **Почему `7z`, а не `unzip`.** В архивах Takeout есть папки с кириллицей
> (`Google Фото`, `Диск`). `unzip` на Linux часто превращает их в кракозябры,
> `7z` корректно работает с UTF-8.

---

## 2. Настройка rclone

Нужны два remote'а с именами ровно **`gdrive`** и **`yandex`** — скрипты ищут их
по именам.

Сервер обычно без браузера, поэтому авторизация делается так: на сервере
получаем команду, выполняем её на Mac/ПК с браузером, копируем токен обратно.

### 2.1. Google Drive → remote `gdrive`

На сервере:

```bash
rclone config
```

| Вопрос | Ответ |
|---|---|
| `n/s/q>` | `n` (новый remote) |
| `name>` | `gdrive` |
| `Storage>` | `drive` (Google Drive) |
| `client_id>` | пусто, Enter |
| `client_secret>` | пусто, Enter |
| `scope>` | `2` (read-only — нужно только читать) |
| `service_account_file>` | пусто, Enter |
| `Edit advanced config?` | `n` |
| `Use web browser...?` | `n` (сервер без браузера) |

Если появится вопрос про общий client_id:

```
Continue using the shared client_id anyway?
```

Отвечай **`y`**. Если ответить `n`, rclone потребует свой `client_id`, и
настройка застрянет на `This value is required`.

Дальше rclone напечатает:

```
Execute the following on the machine with the web browser:

    rclone authorize "drive" "eyJzY29wZSI6ImRyaXZlLnJlYWRvbmx5In0"
```

1. Установи rclone на компьютер с браузером (Mac: `brew install rclone`,
   Windows: [rclone.org/downloads](https://rclone.org/downloads/)).
2. Выполни там эту команду — откроется браузер, войди в нужный Google-аккаунт,
   разреши доступ.
3. В терминале появится JSON вида
   `{"access_token":"...","token_type":"Bearer","refresh_token":"...","expiry":"..."}`.
4. Скопируй его целиком и вставь в `Enter verification code>` на сервере.
5. `Configure this as a Shared Drive?` → `n`.
6. `Keep this "gdrive" remote?` → `y`.

Проверка:

```bash
rclone lsd gdrive:
```

> **Про общий client_id.** rclone использует свой OAuth-клиент, и Google объявил,
> что в течение 2026 года он будет отключён. Пока работает — пользуйся. Для
> надёжности создай свой client_id в Google Cloud Console (включить Drive API,
> создать OAuth-клиент типа «Desktop app») и вписывай его на шагах `client_id` /
> `client_secret`.

### 2.2. Яндекс.Диск → remote `yandex`

```bash
rclone config
```

| Вопрос | Ответ |
|---|---|
| `n/s/q>` | `n` |
| `name>` | `yandex` |
| `Storage>` | `yandex` (Yandex Disk) |
| `client_id>` | пусто, Enter |
| `client_secret>` | пусто, Enter |
| `Use web browser...?` | `n` |
| `Keep this "yandex" remote?` | `y` |

Команда для браузера:

```
rclone authorize "yandex"
```

Дальше так же: выполнить на компьютере с браузером, войти в Яндекс, вставить
токен на сервере.

Проверка:

```bash
rclone lsd yandex:
rclone about yandex:
```

`about` покажет занятое место и квоту.

### 2.3. Remote с полным доступом для очистки Google

Remote `gdrive` из раздела 2.1 — **read-only**, им нельзя удалять файлы. Если
планируешь действие 3 (почистить Google Диск), создай второй remote:

```bash
rclone config
```

| Вопрос | Ответ |
|---|---|
| `name>` | `gdrive-rw` |
| `Storage>` | `drive` |
| `scope>` | `1` (полный доступ) |
| остальное | как у `gdrive` |

Удаление:

```bash
SRC=gdrive-rw:Takeout bash 04-clean-gdrive.sh --yes
```

### 2.4. Где лежит конфиг

```bash
rclone config file
```

Обычно `~/.config/rclone/rclone.conf`. Там хранятся токены — **не передавайте этот файл**

---

## 3. screen

`screen` — виртуальный терминал: запустил долгую команду, отцепился, закрыл
SSH — процесс продолжает работать.

| Что нужно | Команда |
|---|---|
| Создать сессию | `screen -S takeout` |
| Отцепиться | `Ctrl+A`, затем `D` |
| Список сессий | `screen -ls` |
| Вернуться | `screen -r takeout` |
| Вернуться, если «Attached» | `screen -d -r takeout` |
| Прокрутка истории | `Ctrl+A`, затем `[` (выход — `q`) |
| Закрыть изнутри | `exit` или `Ctrl+A`, затем `K` |

`run.sh` создаёт сессию `takeout` сам. Если `screen -ls` пишет
`No Sockets found` — сессия завершилась, смотри лог:

```bash
tail -50 ~/takeout-*.log
```
