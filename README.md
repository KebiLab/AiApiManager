# AiApiManager

CLI-утилиты для управления API ключами и провайдерами AI-моделей.

Made by KebiLab

## Состав

| Утилита | Назначение |
|---------|------------|
| `freemodelapi` | TUI-менеджер ключей + локальный прокси для freemodel.dev с авто-ротацией ключей |
| `claudeapi` | Менеджер ключей и провайдеров для Claude Code (Aerolink / FreeModels) |

---

## freemodelapi

TUI-интерфейс для управления ключами API freemodel.dev и HTTP-прокси с автоматическим переключением ключей при ошибках.

### Возможности

- Просмотр, добавление, удаление ключей
- Локальный HTTP-прокси на `http://localhost:17890`
- Авто-ротация ключей при 401 / 429 / 402 / 403 / 5xx
- Поддержка Anthropic (`x-api-key`) и OpenAI (`Authorization: Bearer`) форматов
- Кулдаун 5 минут для восстановления ключей

### Установка

```powershell
irm https://raw.githubusercontent.com/KebiLab/AiApiManager/main/install.ps1 | iex
```

Или вручную: скопируйте файлы `freemodelapi.ps1` и `freemodelapi.cmd` в папку, добавленную в PATH.

### Использование

```powershell
freemodelapi              # TUI: [A]dd [D]elete [S]et active [P]roxy toggle [Q]uit
freemodelapi add <name> <key>   # добавить ключ
freemodelapi list         # показать ключи
freemodelapi start        # запустить прокси в фоне
freemodelapi stop         # остановить прокси
freemodelapi status       # статус прокси
freemodelapi reset        # сбросить флаги exhausted
```

### Настройка OpenCode

В `opencode.json` измените `baseURL` провайдеров на:

```json
{
  "provider": {
    "freemodels": {
      "npm": "@ai-sdk/anthropic",
      "name": "FreeModels",
      "options": {
        "baseURL": "http://localhost:17890",
        "apiKey": "{env:FREEMODEL_API_KEY}"
      }
    },
    "freemodels-gpt": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "FreeModels",
      "options": {
        "baseURL": "http://localhost:17890/v1",
        "apiKey": "{env:FREEMODEL_API_KEY}"
      }
    }
  }
}
```

---

## claudeapi

Менеджер API ключей и провайдеров для Claude Code.

### Возможности

- Переключение между провайдерами (Aerolink / FreeModels)
- TUI для управления ключами
- Автоматическое обновление `~/.claude/settings.json`
- Авто-ротация ключей при 402 rate limit

### Установка

```powershell
irm https://raw.githubusercontent.com/KebiLab/AiApiManager/main/install.ps1 | iex
```

### Использование

```powershell
claudeapi                    # TUI: [A]dd [D]elete [S]et active [P]rovider [Q]uit
claudeapi add <name> <key>   # добавить ключ (авто-детект провайдера)
claudeapi provider aerolink  # переключить на Aerolink
claudeapi provider freemodel # переключить на FreeModels
claudeapi list               # показать ключи
claudeapi status             # текущий провайдер и ключ
```

### Провайдеры

| Провайдер | Префикс ключа | Base URL |
|-----------|---------------|----------|
| Aerolink | `aero_live__` | `https://capi.aerolink.lat/` |
| FreeModels | `fe_oa_` | `https://cc.freemodel.dev` |

---

## Требования

- Windows 10/11
- PowerShell 5.1+
- (для freemodelapi) OpenCode с настроенным провайдером
- (для claudeapi) Claude Code (npm)

## Лицензия

MIT
