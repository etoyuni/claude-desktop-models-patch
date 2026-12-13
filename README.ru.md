# Патч валидации model ID в Claude Desktop (macOS)

[English version](README.md)

Один bash-скрипт, который патчит Claude Desktop на macOS и убирает локальную
проверку model ID для сторонних провайдеров типа Gateway / Mantle. После
патча провайдер может использовать настоящее имя модели, например `glm-5.2`,
а не маршрут, который обязан выглядеть как модель Anthropic.

Скрипт меняет только локальную логику проверки внутри бандла приложения. Он
не создаёт шлюз, не запрашивает, не хранит и не отправляет API-ключи и не
вмешивается в сетевой трафик.

Проект не связан с Anthropic и не является частью Claude Desktop, Claude Code
или Claude Web. Используйте на свой риск и проверьте, что это не нарушает
условия используемого вами ПО и модельных сервисов.

## Требования

- macOS с установленным Claude Desktop (`/Applications/Claude.app` или
  `~/Applications/Claude.app`)
- `python3` (сборка из Command Line Tools или Homebrew, подойдёт любая)
- стандартные утилиты macOS: `codesign`, `PlistBuddy`, `osascript` — ничего
  ставить не нужно

Протестировано на Claude Desktop 7.37095.0, macOS arm64.

## Использование

```sh
curl -fLO https://raw.githubusercontent.com/etoyuni/claude-desktop-models-patch/main/Patch-Claude-ThirdParty-Models-macOS.sh
chmod +x Patch-Claude-ThirdParty-Models-macOS.sh

./Patch-Claude-ThirdParty-Models-macOS.sh             # только статус (по умолчанию)
./Patch-Claude-ThirdParty-Models-macOS.sh --apply     # применить патч
./Patch-Claude-ThirdParty-Models-macOS.sh --revert    # восстановить из бэкапов
```

Параметры:

| Параметр | Описание |
|---|---|
| `--apply` | Применить патч |
| `--revert` | Восстановить оригинальные файлы |
| `--app PATH` | Указать нестандартный путь к Claude Desktop |
| `--dry-run` | Вместе с `--apply`: показать, что будет сделано, ничего не менять |
| `--skip-launch` | Не запускать Claude Desktop после патча |

Рекомендуемый порядок:

1. Включите Developer Mode в настройках Claude Desktop и один раз откройте
   страницу моделей / провайдеров.
2. Запустите скрипт без аргументов; статус должен показать `needs-patch`
   для обоих архивов.
3. Запустите `--apply`. Скрипт закроет Claude Desktop, применит патч,
   перевыпустит подпись и запустит приложение.
4. Добавьте или пересохраните провайдера на странице моделей / провайдеров
   с настоящим model ID.

Пример для Claude-совместимого шлюза:

```
Provider:        Gateway
Base URL:        https://ascengate.me
Auth scheme:     bearer
Model ID:        glm-5.2
Display name:    GLM-5.2
```

## Как это работает

На macOS валидация model ID находится в двух архивах внутри приложения:
`Contents/Resources/app.asar` и `Contents/Resources/ion-dist.asar`. Скрипт
заменяет функцию проверки так, чтобы она всегда проходила:

```
function ix(e){return Qb(e)?{ok:!0}:{ok:!1,reason:"expected a gateway model route ..."}}
```

становится

```
function ix(e){return{ok:!0}}            (дополнена пробелами до исходной длины)
```

Замена сохраняет байтовую длину, поэтому смещения файлов в asar и размер
заголовка не меняются. Поверх этого macOS добавляет несколько уровней защиты,
которые скрипт обрабатывает:

1. Пересчитываются per-file хэши целостности в заголовке каждого asar для
   изменённых файлов.
2. Обновляются хэши `ElectronAsarIntegrity` в `Contents/Info.plist`
   (SHA256 JSON-заголовка asar).
3. Пересчитывается digest `__DATA_CONST,__asar_integrity`, вшитый в бинарник
   Electron Framework, на основе обновлённого plist.
4. Бандл подписывается заново ad-hoc подписью, потому что оригинальная
   подпись Developer ID больше не соответствует изменённым файлам.
5. Если App Management (TCC) macOS блокирует запись внутрь `/Applications`,
   скрипт патчит клон бандла и подменяет бандлы переименованием каталогов,
   сохраняя нетронутый оригинал как бэкап.

## Бэкапы и восстановление

Всё хранится в `~/.claude-desktop-tweak-models/backups/<App>/`:

- `app.asar`, `ion-dist.asar`, `Info.plist`, `Electron Framework` — бэкапы
  отдельных файлов
- `bundle-original/` — нетронутый оригинальный бандл с оригинальной подписью
  (используется, когда App Management блокирует прямую запись)

`--revert` восстанавливает исходное состояние. Если скрипт сообщает
`No known validation snippet was found`, значит Claude Desktop изменил
встроенный код и правила поиска в скрипте нужно обновить.

## Замечания и ограничения

- Автообновление Claude Desktop заменяет пропатченные файлы. После каждого
  обновления запускайте `--apply` заново.
- Ad-hoc подпись заменяет оригинальную подпись Developer ID от Anthropic.
  Приложение работает как обычно, но ранее сохранённые элементы Keychain
  могут стать недоступными, поэтому возможен разовый повторный вход в аккаунт.
- Скрипт не включает Developer Mode и не настраивает провайдеров — это
  делается в интерфейсе самого Claude Desktop.
- Патчится только валидация model ID для gateway/mantle; больше ничего в
  приложении не меняется.

## Благодарности

Проект сделан на базе
[Guojiz/claude-desktop-tweak-models](https://github.com/Guojiz/claude-desktop-tweak-models).
Тот репозиторий предназначен для Claude Desktop под Windows (PowerShell-скрипты);
этот репозиторий — портирование того же патча на macOS.
