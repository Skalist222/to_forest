# myvpn — аварийное развёртывание Xray

Один `install.sh`, без Docker, панели управления и домена собственного сайта. Для чистого VPS с Ubuntu 22.04/24.04 или Debian 12/13, systemd, публичным IPv4 и архитектурой x86_64/ARM64. Эти версии ОС — целевая среда, а не матрица проведённых интеграционных испытаний.

## 1. Развёртывание

Создайте репозиторий `myvpn` на GitHub, загрузите `install.sh`, `README.md`, `.gitignore`. Публичный репозиторий допустим: файлы не содержат ключей. Подставьте имя владельца репозитория вместо `YOUR_LOGIN`.

```bash
curl -fL https://raw.githubusercontent.com/YOUR_LOGIN/myvpn/main/install.sh -o /tmp/myvpn-install.sh && sudo bash /tmp/myvpn-install.sh
```

При необходимости укажите публичный IP вручную:

```bash
curl -fL https://raw.githubusercontent.com/YOUR_LOGIN/myvpn/main/install.sh -o /tmp/myvpn-install.sh && sudo bash /tmp/myvpn-install.sh --ip NEW_PUBLIC_IPV4
```

При развёртывании из публичного репозитория проверяйте содержимое скачанного скрипта перед выполнением. Для воспроизводимости можно вместо `main` указывать конкретный SHA коммита. Для приватного репозитория используйте аутентифицированный git clone (не вставляйте токен в публичную команду).

В панели провайдера VPS разрешите входящий TCP 443 и TCP 8445; оставьте разрешённым свой SSH. Скрипт сам добавляет правила только в уже активный UFW. Он не включает firewall и не изменяет SSH. Порты должны быть свободны, если только их не занимает ранее установленный myvpn. Серверу требуется исходящий доступ к GitHub, DNS, github.com:443 и интернету.

## 2. Архитектура

| Параметр | Основной | Резервный |
|---|---|---|
| Протокол | VLESS | VLESS |
| Транспорт | XHTTP (auto) | XHTTP (auto) |
| Защита | REALITY | TLS 1.2+ |
| TCP-порт | 443 | 8445 |
| Server name | github.com | публичный IP нового VPS |
| Проверка сервера | REALITY X25519 | SHA-256 pin конечного сертификата |

Xray-core закреплён на v26.10.31 (версия прежнего сервера). Архив скачивается из официального GitHub Releases; SHA-256 проверяется по `.dgst` того же релиза. При сознательном обновлении можно передать `--version vX.Y.Z`; нужна совместимая версия Xray. Приватный ключ REALITY, UUID, shortId и XHTTP path создаются на VPS. Используется один UUID для обоих профилей; это одна учётная запись, а не многопользовательская панель.

Резервный TLS использует самоподписанный конечный сертификат с IP SAN, CA:FALSE и пиннингом; `allowInsecure` не используется. При повторном запуске сертификат обновится при смене IP либо если осталось меньше 30 дней до истечения срока. После обновления нужно заново скачать резервный клиентский JSON. Автоматического продления сертификата таймером нет. Срок выпуска — 365 дней.

## 3. Подключение Windows

Показать основную ссылку:

```bash
sudo cat /root/myvpn-client/reality-link.txt
```

Импортируйте её в клиент с поддержкой VLESS + XHTTP + REALITY. Вариант без GUI: скопируйте `reality.json` и `tls.json` на ПК по SSH/SCP. Если прямой root SSH разрешён, из PowerShell:

```powershell
scp root@NEW_PUBLIC_IPV4:/root/myvpn-client/reality.json .
scp root@NEW_PUBLIC_IPV4:/root/myvpn-client/tls.json .
```

Если root SSH запрещён, передайте файлы через свой административный аккаунт с ограниченными правами доступа. Не делайте эти файлы публичными.

Запуск на Windows с совместимым Xray-core (например, той же версии v26.10.31):

```powershell
.\xray.exe run -config .\reality.json
```

Для резервного канала остановите основной Xray и запустите:

```powershell
.\xray.exe run -config .\tls.json
```

Оба JSON используют локальный SOCKS5 `127.0.0.1:10808`; одновременно их запускать нельзя. Это SOCKS-прокси, а не системный TUN: приложения должны использовать этот прокси. Проверка на Windows:

```powershell
curl.exe --noproxy "" --socks5-hostname 127.0.0.1:10808 https://example.com/
Test-NetConnection NEW_PUBLIC_IPV4 -Port 443
Test-NetConnection NEW_PUBLIC_IPV4 -Port 8445
```

TLS-профиль передаётся именно JSON, поскольку не все GUI-клиенты корректно импортируют pin сертификата из VLESS-ссылок. При использовании GUI убедитесь, что поддерживаются XHTTP и `pinnedPeerCertSha256`.

## 4. Восстановление после потери VPS

Сразу после первой установки сохраните `/var/lib/myvpn/state.json` отдельно от сервера в зашифрованном хранилище. Это главный секрет: внутри ключ REALITY, UUID, TLS-ключ, сертификат и прочие параметры. Не коммитьте его, серверный config.json и клиентские профили в GitHub.

Например, при разрешённом root SSH на Windows:

```powershell
scp root@NEW_PUBLIC_IPV4:/var/lib/myvpn/state.json .\myvpn-state.json
```

При аварии загрузите бэкап на новый VPS по защищённому каналу и перед повторной установкой положите его на место:

```bash
sudo install -d -m 700 /var/lib/myvpn
sudo install -m 600 /PATH/TO/myvpn-state.json /var/lib/myvpn/state.json
```

Затем выполните обычную команду установки. UUID, REALITY-ключи, shortId и XHTTP path сохранятся. Адрес подключения нужно изменить на новый IP. TLS-сертификат и его pin при смене IP будут новыми; используйте свежий tls.json. Если бэкапа нет, установщик создаст новые ключи; клиентские настройки надо заменить полностью. По одному старому IP восстановить старый приватный ключ невозможно.

## 5. Управление и диагностика

```bash
sudo systemctl status myvpn --no-pager
sudo journalctl -u myvpn -n 100 --no-pager
sudo journalctl -u myvpn -f
sudo systemctl restart myvpn
sudo ss -ltnp
sudo /opt/myvpn/bin/xray run -test -config /etc/myvpn/config.json
```

Расположение файлов:

- `/opt/myvpn/bin/xray` — Xray-core.
- `/etc/myvpn/config.json` — рабочая конфигурация сервера (секрет).
- `/etc/systemd/system/myvpn.service` — автозапуск, непривилегированный пользователь и capability для 443.
- `/var/lib/myvpn/state.json` — секрет для восстановления.
- `/root/myvpn-client/` — клиентские профили, ссылка и параметры.

При установке проверяются три JSON через Xray, запуск systemd, наличие обоих TCP-портов и реальный HTTPS-запрос через временный локальный SOCKS5-клиент для каждого профиля. При ошибке запуска предпринимается откат предыдущего бинарника, конфигурации и unit. При неуспешном сетевом тесте установщик возвращает ошибку, но сохраняет работающий сервис и параметры для диагностики. Локальный тест не проверяет доступность из внешней сети — это отдельно проверяется с ПК. Повторный запуск сохраняет учётные данные при наличии state.json.

## 6. Проверки и ограничения

При подготовке прошли: `bash -n`, компиляция встроенных Python-блоков, тест генерации конфигураций с заглушкой команды Xray x25519, сохранение ключей при повторном запуске, смена сертификата при новом IP, проверка SHA-256 pin настоящего сертификата OpenSSL. Настоящий Xray и systemd на VPS в среде подготовки не запускались: нет доступа к загрузке релиза из контейнера. Скрипт сам выполняет эти проверки на новом VPS; успешный запуск заранее не гарантирован.

Официальная документация:
- https://github.com/XTLS/Xray-core/releases/tag/v26.10.31
- https://xtls.github.io/en/config/transports/reality.html
- https://xtls.github.io/en/config/transports/xhttp.html
- https://xtls.github.io/en/config/transports/tls.html
