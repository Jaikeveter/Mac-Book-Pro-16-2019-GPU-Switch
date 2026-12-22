# GPU Switch

Небольшое меню-бар приложение для MacBook Pro с двумя видеокартами (Intel + Radeon).
На macOS нет штатного выбора GPU для отдельного приложения, поэтому приложение
автоматизирует системные режимы и обход для Qt-приложений.

Возможности:

- **Radeon** — принудительно включает дискретную видеокарту, пока запущено
  приложение с этим правилом (через AppleGraphicsControl, для этого нужны права
  обычного пользователя).
- **Intel** — запускает приложение с `QSG_RHI_BACKEND=opengl` (обходит
  принудительный mux-switch из Qt 6 Metal) и автоматически перезапускает его на
  встроенной видеокарте, даже если приложение открыли не из GPU Switch (из Dock
  или Spotlight), а также если оно уже держит Radeon. Проверено на Max.
- **Авто** — поведение macOS по умолчанию.
- Правило «для приложений без правила»: Авто или Radeon.
- В меню-баре: подменю «Видеокарта» с глобальным переключением
  «Авто (по правилам) / Intel / Radeon» (глобальный режим перекрывает правила
  приложений и запоминается) и галочка «Запускать при входе».
- В строке меню показывается активная видеокарта текстом: `Intel` — работает
  встроенная, `AMD` — дискретная Radeon, `GPU` — состояние неизвестно. Цветные
  логотипы не используются, поэтому товарные знаки не воспроизводятся.

Приложение должно быть запущено, чтобы правила работали. Окно можно закрыть —
пункт остаётся в строке меню. В Dock приложение не показывается (`LSUIElement`),
в Cmd+Tab тоже; при автозапуске окно не открывается само. Автозапуск при входе
настроен через LaunchAgent `~/Library/LaunchAgents/local.gpuswitch.plist` (ключ
`RunAtLoad`) и переключается галочкой в меню.

Сборка: `./build.sh` (нужны только Command Line Tools, Xcode не требуется).

Лицензия: MIT, см. `LICENSE`.

## Правовая оговорка

Проект не связан с Apple, Intel Corporation или Advanced Micro Devices, Inc.
и не одобрен ими. Названия Intel и AMD — товарные знаки соответствующих
компаний; они используются исключительно для обозначения активной видеокарты.

## Disclaimer

This is an unofficial project, not affiliated with or endorsed by Apple, Intel
Corporation, or Advanced Micro Devices, Inc. The Intel and AMD names are
trademarks of their respective owners and are used solely to indicate the active
GPU.

Иконка приложения: `AppIcon.icns` (исходник — `icon-gen/AppIcon-1024.png`, генератор —
`icon-gen/make_icon.py`). Пересобрать иконку:

```sh
python3 icon-gen/make_icon.py   # нужны Pillow и numpy
cp icon-gen/AppIcon.icns AppIcon.icns
./build.sh
```
