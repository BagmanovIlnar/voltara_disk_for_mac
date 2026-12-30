# Voltara Disk

Монтирование дисков и образов **ext2 / ext3 / ext4 на macOS** через FSKit — без kext, без macFUSE, без ядра.
Одно приложение, один модуль ФС, Swift 6, ноль зависимостей. Чтение и запись.

```
Voltara.app ── launcher (SwiftUI) ──► VoltaraFS.appex ──► FSKit ──► /Volumes/<метка>
                                          └── VoltaraCore: парсер ext2/3/4 (тот же код в CLI и проверках)
```

## Статус

| Часть | Состояние |
|---|---|
| Парсер ext2/3/4 (`VoltaraCore`) | ✅ 14 проверок на образах `mke2fs` и синтетике; каждая операция записи сверяется с `e2fsck` |
| Запись (`Ext4Writer`) | ✅ create/write/truncate/mkdir/symlink/hard link/rename/unlink/rmdir, extents и indirect-блоки, журнал jbd2 (legacy и checksum v3), replay после сбоя, откат неудавшейся операции |
| Модуль FSKit (`VoltaraFS`) | ✅ чтение и запись, склейка проверена тестом без ядра; ⏳ живое монтирование — только с подписью команды разработки |
| Приложение (`Voltara.app`) | ✅ собирается и запускается; ⏳ монтирование из приложения — macOS 27+ (`FSClient.mountSingleVolume`) |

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

Том монтируется на чтение и запись: Finder копирует файлы в обе стороны, удаляет, переименовывает. Владелец файлов игнорируется (`FSVolumeAlwaysIgnoreOwnership`): новые файлы пишутся от uid 0 и видны как ваши. Ресурс без записи (например, образ, открытый только для чтения) монтируется read-only.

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

## Что умеет, чего нет

| Есть | Нет |
|---|---|
| extents любой глубины, indirect blocks (ext2/3), 64-bit, flex_bg, metadata_csum, large_dir | **bigalloc** (cluster-разметка) — `.recognized`, не монтируется |
| Каталоги линейные и htree (htree при первом изменении переписывается линейно — Linux это допускает, `e2fsck -D` строит индекс заново) | **Шифрование** (incompat `encrypt`), inline_data и другие неизвестные incompat-фичи — `.recognized` |
| Журнал: replay незачекпоинченных транзакций при монтировании, запись каждой операции одной транзакцией jbd2 (форматы legacy и checksum v3) | Журнал checksum v1 (compat) и v2 — только чтение; fast commit — только чтение |
| Запись: файлы, каталоги, symlink'и, жёсткие ссылки, дыры, усечение, откат неудавшейся операции | Расширенные атрибуты, ACL, quotas — не экспортируются; спецфайлы (устройства, FIFO, сокеты) видны, не создаются и не открываются |
| Образы, slice'и, физические диски | GPT/MBR сам не парсит — slice даёт ядро |

Каждая операция — одна транзакция журнала, сразу же чекпоинтованная: сбой посреди операции теряет только её, committed-данные переживают сбой (проверено тестом). Логи модуля — Console.app, процесс `VoltaraFS`. Ошибки парсера: `corrupt`/`unsupported` с адресом, короткое чтение → `EIO`.

## Разработка

```sh
sh Tests/Fixtures/make.sh          # образы ext4.img (8M, extents/64bit/csum) и ext3.img (2M, indirect)
swift run voltara-test             # 14 проверок, exit 1 при провале (XCTest в CLT нет — harness свой)
VOLTARA_BISECT=1 swift run voltara-test   # каждая операция записи отдельно → e2fsck -fn (нужен e2fsprogs)
swift run voltara-ls Tests/Fixtures/ext4.img
```

Оракул для записи — `e2fsck -fn` из e2fsprogs (`brew install e2fsprogs`): после каждой операции копия образа должна проходить проверку без единого замечания; формат журнала сверяется тем, что `e2fsck` сам умеет replay наши транзакции.

- `Sources/VoltaraCore/` — `BlockDevice` (файл, `/dev`, FSKit-устройство через `AlignedBlockDevice`), `Ext4` (чтение: superblock → group descriptors → inode → extents/indirect → dirent), `Ext4Writer` (запись: кэш блоков, аллокаторы битмапов, inode, `transaction` с откатом), `Ext4Files` (extent-деревья, indirect-блоки, запись/усечение), `Ext4Dirs` (каталоги, namespace-операции), `Ext4Journal` (jbd2: replay, commit, checkpoint), `Crc32c`. Ничего не знает про FSKit и UI.
- `Sources/VoltaraFS/` — `Ext4FileSystem` (probe/load/unload/check), `Ext4Volume` (V1-протоколы FSKit, macOS 15.4+; на них же собраны модули Apple), `Ext4Item` (кэш по inode). `Ext4Extension.swift` — только для appex, исключён из SwiftPM-таргета.
- `Sources/VoltaraApp/` — launcher: список ext-томов, «Open image…», Eject, статус модуля.
- `plan.md` — что вырезано и почему, проверенные факты по FSKit, порядок работ и открытые вопросы (шаг 0).
- Образы `*.img` в git не лежат — генерируются `make.sh`.

## Лицензия

MIT © 2026 BagmanovIlnar
