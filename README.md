# Voltara Disk

Монтирование дисков и образов **ext2 / ext3 / ext4 на macOS** через FSKit — без kext, без macFUSE, без ядра.
Одно приложение, один модуль ФС, Swift 6, ноль зависимостей. Только чтение.

```
Voltara.app ── launcher (SwiftUI) ──► VoltaraFS.appex ──► FSKit ──► /Volumes/<метка>
                                          └── VoltaraCore: парсер ext2/3/4 (тот же код в CLI и проверках)
```

## Статус

| Часть | Состояние |
|---|---|
| Парсер ext2/3/4 (`VoltaraCore`) | ✅ работает: 7 проверок на образах `mke2fs` и синтетике, CLI |
| Модуль FSKit (`VoltaraFS`) | ✅ собирается Xcode 27 без предупреждений, склейка проверена тестом; ⏳ регистрация и монтирование — только с подписью команды разработки |
| Приложение (`Voltara.app`) | ✅ собирается и запускается; ⏳ монтирование из приложения — macOS 27+ (`FSClient.mountSingleVolume`) |
| Запись | ✂️ не планируется в этой версии (`EROFS`) |

## Требования

- macOS **26** или новее (для запуска приложения и модуля; монтирование из приложения — **27**).
- Для CLI и проверок достаточно Command Line Tools (Swift 6).
- Для приложения и модуля — **Xcode** с SDK macOS 26+ и подпись с entitlements `com.apple.developer.fskit.*`. Они restricted: Xcode выдаёт их только платному Apple Developer Program (Personal Team — нет, это видно в `DVTPortalCachedPortalCapabilities.json`). Без программы — «план B» ниже (SIP off + AMFI off).
- Для сборки тестовых образов — `e2fsprogs` (`brew install e2fsprogs`), только разработчикам.

## Запуск

### CLI: посмотреть дерево без установки

```sh
swift build
.build/debug/voltara-ls Tests/Fixtures/ext4.img            # всё дерево
.build/debug/voltara-ls Tests/Fixtures/ext4.img /dir       # поддерево
sudo .build/debug/voltara-ls /dev/rdisk4s2                 # физический диск: только чтение, нужен root
```

`voltara-ls <image.img | /dev/rdiskNsM> [path]` печатает пути и размеры. Номер slice'а — `diskutil list`.
Целый диск с таблицей разделов не читается: `diskutil image attach --noMount image.img` → брать `/dev/rdiskNsM`.

### Приложение

```sh
brew install xcodegen      # один раз; после правки project.yml — снова `xcodegen generate`
xcodegen generate
open Voltara.xcodeproj
```

1. В обоих таргетах (**Voltara** и **VoltaraFS**) → Signing & Capabilities → выбрать Team из платной программы. Без неё Xcode не соберёт: «requires a provisioning profile»; ad-hoc «Sign to Run Locally» вырезает restricted entitlements, и система модуль не регистрирует.
2. Run (scheme `Voltara`). Приложение установится вместе с модулем.
3. Включить модуль: **System Settings → General → Login Items & Extensions → File System Extensions → Voltara ext4** (кнопка «Module settings» в приложении открывает этот раздел).
4. **Open image…** → выбрать `.img` с ext-разделом (или целым диском). Приложение прикрепит образ (`diskutil image attach --noMount`) и смонтирует каждый ext slice только на чтение; Finder откроется. Физический диск с разделом «Linux filesystem» (GPT) или типом 0x83 (MBR) должен монтироваться автоматически — это проверяется в шаге 0 `plan.md`.
5. Eject — свайпом в списке (то же, что `diskutil unmount`); образ потом отсоединить: `diskutil eject /dev/diskN`.

### Без Apple Developer Program (план B — только своя дев-машина)

Entitlement модуля restricted, поэтому система должна перестать проверять подписи:
1. Recovery (удерживать кнопку питания при включении → Options) → Utilities → Startup Security Configuration → **Reduced Security**.
2. Снова Recovery → Utilities → Terminal → `csrutil disable` → перезагрузка.
3. `sudo nvram boot-args="amfi_get_out_of_my_way=0x1"` → перезагрузка.
4. `sh Tools/planb.sh` — собирает без подписи, ставит ad-hoc-подпись с entitlements (внутри appex, снаружи приложение), запускает приложение, прикрепляет `Tests/Fixtures/ext4.img` и печатает лог `fskitd`.

Пока так — SIP и AMFI выключены для всей системы. Откат: `sudo nvram -d boot-args`, Recovery → `csrutil enable` → Full Security.

Том всегда read-only, владелец файлов игнорируется (`FSVolumeAlwaysIgnoreOwnership`) — всё читается от текущего пользователя.

## Настройка

Своих настроек нет — не нужны. Что можно поменять в `project.yml` и пересоздать проект (`xcodegen generate`):

| Что | Где |
|---|---|
| Идентификаторы (`com.voltara.app`, `com.voltara.fskit`), команда/версия | `settings.base`, `PRODUCT_BUNDLE_IDENTIFIER` |
| Имя модуля в System Settings и тип тома (`statfs`) | `CFBundleDisplayName`, `FSShortName: ext4` |
| Имя файловой системы в Дисковой утилите | `FSPersonalities.ext4.FSName` |
| Какие разделы система предлагает модулю | `FSMediaTypes`: GPT `0FC63DAF-…` (Linux filesystem), MBR `Linux` (0x83), `Partitionless` |
| Права | `App/*.entitlements` |

Минимальная версия macOS — `deploymentTarget` в `project.yml` и `platforms` в `Package.swift`.

## Что читается, что нет

| Есть | Нет |
|---|---|
| extents любой глубины, indirect blocks (ext2/3), 64-bit, flex_bg, metadata_csum, large_dir | **Запись** — все изменяющие операции возвращают `EROFS`, том монтируется с `readOnly` |
| Каталоги: линейные и htree (читаются как линейные) | **bigalloc** (cluster-разметка) — `.recognized`, не монтируется |
| Файлы, каталоги, symlink'и (fast/slow), жёсткие ссылки, дыры → нули | **Шифрование** (incompat `encrypt`) и другие неизвестные incompat-фичи — `.recognized` |
| Игнорирование dirty-журнала (читаем как есть) | **Replay журнала**: после некорректного размонтирования данные могут быть неконсистентны — лучше подключать чисто отмонтированные тома |
| Спецфайлы (устройства, FIFO, сокеты) видны, не открываются | Расширенные атрибуты, ACL, quotas — не экспортируются |
| Образы, slice'и, физические диски | GPT/MBR сам не парсит — slice даёт ядро |

Логи модуля — Console.app, процесс `VoltaraFS`. Ошибки парсера: `corrupt`/`unsupported` с адресом, короткое чтение → `EIO`.

## Разработка

```sh
sh Tests/Fixtures/make.sh          # образы ext4.img (8M, extents/64bit/csum) и ext3.img (2M, indirect)
swift run voltara-test             # 7 проверок, exit 1 при провале (XCTest в CLT нет — harness свой)
swift run voltara-ls Tests/Fixtures/ext4.img
```

- `Sources/VoltaraCore/` — `BlockDevice` (файл, `/dev`, FSKit-устройство через `AlignedBlockDevice`) и `Ext4` (superblock → group descriptors → inode → extents/indirect → dirent, lookup пути, чтение). Не знает про FSKit и UI.
- `Sources/VoltaraFS/` — `Ext4FileSystem` (probe/load/unload/check), `Ext4Volume` (V1-протоколы FSKit, macOS 15.4+; на них же собраны модули Apple), `Ext4Item` (кэш по inode). `Ext4Extension.swift` — только для appex, исключён из SwiftPM-таргета.
- `Sources/VoltaraApp/` — launcher: список ext-томов, «Open image…», Eject, статус модуля.
- `plan.md` — что вырезано и почему, проверенные факты по FSKit, порядок работ и открытые вопросы (шаг 0).
- Образы `*.img` в git не лежат — генерируются `make.sh`.

## Лицензия

MIT © 2026 BagmanovIlnar
