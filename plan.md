# Voltara Disk

Монтирование ext2/3/4 на macOS через FSKit — без kext и macFUSE. Swift 6, SwiftUI, SwiftPM.
Дальше — NTFS на запись; FAT32/exFAT не делаем (macOS монтирует их сам — на этой машине это FSKit-модули `com.apple.fskit.msdos`/`exfat`).

## Что вырезано

| Было в плане | Вердикт |
|---|---|
| FAT32, exFAT | Родные FSKit-модули Apple (r/w). Пользы ноль. Конфликт исключён: наш `probeResource` отвечает `.notRecognized` без ext-magic, `FSMediaTypes` объявлены только для Linux-разделов. |
| NTFS | Read-only дублирует системный. Нужна только запись — самое дорогое здесь (журнал, `$MFT`, `$Bitmap`, индексы). После ext4. |
| «Общие механизмы: метаданные, каталоги, кэш, блокировки, журналирование» | Не проектируем. У ФС общего только `BlockDevice`. Кэш — когда профайлер скажет. Журнал — свой у каждой ФС и для read-only не нужен. |
| Настройки, уведомления | Настройки — в System Settings → File System Extensions (система). Уведомлений нет. |
| GPT/MBR парсер | Не нужен: ядро режет диск, `FSBlockDeviceResource` приходит готовым slice'ом. |

## Структура

```
Package.swift                    SwiftPM, Swift 6, ноль зависимостей; product: VoltaraCore
Sources/
  VoltaraCore/                   читатель ФС; не знает ни про FSKit, ни про UI
    BlockDevice.swift            protocol BlockDevice, FileBlockDevice (pread), AlignedBlockDevice (поверх секторных устройств)
    Ext4.swift                   read-only ext2/3/4: superblock → group desc → inode → extents/indirect → dirent; path walk
  VoltaraFS/                     модуль FSKit (V1-протоколы, macOS 15.4+; Apple-модули на 27.2 собраны на них же)
    Ext4Extension.swift          @main, UnaryFileSystemExtension (только для appex, исключён из SwiftPM-таргета)
    Ext4FileSystem.swift         Ext4FileSystem (probe/load/unload/check), Ext4Volume: FSVolume (Operations + ReadWrite + PathConf), Ext4Item
  VoltaraApp/VoltaraApp.swift    SwiftUI: список ext-томов, «Open image…» (hdiutil attach -nomount → FSClient.mountSingleVolume), Eject
  voltara-ls/                    CLI: `voltara-ls <image|/dev/rdiskNsM> [path]` — дерево без FSKit
  voltara-test/                  проверки: `swift run voltara-test`, exit 1 при провале (7 тестов)
Tests/Fixtures/                  ext4.img (8M, extents/64bit/csum, 999 файлов, symlink'и), ext3.img (2M, indirect blocks); в git их нет: `brew install e2fsprogs && sh Tests/Fixtures/make.sh`
project.yml → Voltara.xcodeproj  `xcodegen generate`; таргеты Voltara.app + VoltaraFS.appex (entitlements и Info.plist в App/)
plan.md
```

Решения:
- `FSItemID` = номер inode; один `FSItem` на inode (кэш в `Ext4Volume`, reclaim чистит). `Ext4` — неизменяемый `Sendable` struct, без кэшей.
- Парсинг — `loadUnaligned` + насыщающая арифметика (`clampedTimes`/`clampedPlus`): мусор на диске даёт ошибку, не крэш.
- Каталоги читаются линейно по блокам, htree-индекс пропускается эвристикой (блок, начинающийся с `inode == 0` и `rec_len == blockSize`). Lookup перечитывает каталог целиком — кэш по inode, если станет медленно.
- Probe: `.usable` если читается; `.recognized` если ext с неподдерживаемыми фичами; иначе `.notRecognized`. Грязный журнал — читаем всё равно (read-only).
- Запись — `EROFS` из каждого мутирующего обработчика + `requestedMountOptions = [.readOnly]` (26.4+), чтобы ядро само показывало том как read-only.
- Данные файла идут через `read(from:at:length:into:)` поверх `Ext4.read()`. Kernel-Offloaded I/O (extent'ы напрямую ядру) — если профайлер покажет.
- `FSBlockDeviceResource` принимает только секторные чтения → `AlignedBlockDevice(base: FSKitReader, sector: physicalBlockSize)`. `FSPathURLResource` (файл образа или `/dev/*` из приложения) → `FileBlockDevice`.
- Физические диски: то же самое, `FSMediaTypes` в Info.plist перечисляют GPT GUID `0FC63DAF-8483-4772-8E79-3D69D8477DE4`, MBR-тип `Linux` (0x83) и `Partitionless`.

## Факты по FSKit (проверено на этой машине: macOS 27.2.1, SDK 27.2)

- Точка расширения: `EXAppExtensionAttributes.EXExtensionPointIdentifier = com.apple.fskit.fsmodule`. Personalities: `FSPersonalities.<имя>.FSName/FSSubType`, `FSShortName` = `statfs.f_fstypename`. Образец — `/System/Library/ExtensionKit/Extensions/com.apple.fskit.msdos.appex/Contents/Info.plist`.
- Entitlements: модуль — `com.apple.developer.fskit.fsmodule`; клиент `FSClient.mountSingleVolume` (27.0+) — `com.apple.developer.fskit.mount`. Оба restricted: ad-hoc подпись → `Killed: 9` («code has restricted entitlements»). Значит без Xcode + команды разработки модуль не запустить; `sudo mount -t ext4` тоже не путь — `fskitd`: «Attempt to start non-Apple extension on behalf of root».
- V1-протоколы (`FSVolume.Operations`, `ReadWriteOperations`, `PathConfOperations`, `FSUnaryFileSystemOperations`, `FSManageableResourceMaintenanceOperations`) помечены deprecated в 27, но Apple-модули на 27.2 собраны на них. `startCheck` обязателен: без «пройденной проверки» блочное устройство не монтируется.
- Command Line Tools: нет XCTest/swift-testing, нет SwiftUI-макросов (`@State`, `@Observable`) → приложение на `ObservableObject`/`@StateObject`, проверки самописные. С Xcode можно вернуть.
- `mke2fs -d` не строит htree-каталоги → htree проверен синтетикой; для настоящего нужен Linux.
- Xcode 27: таргет модуля — `extensionkit-extension` (кладёт appex в `Contents/Extensions/`; `app-extension` даёт предупреждение и PlugIns). Идентификатор appex обязан начинаться с идентификатора приложения: `com.voltara.app.VoltaraFS`. XcodeGen перезаписывает файл entitlements — ключи задаются в `project.yml` (`entitlements.properties`).
- Personal Team не хватает: в `DVTPortalCachedPortalCapabilities.json` FSKit Module/Mounter имеют `validTeamTypes` = APPLE_DEVELOPER_PROGRAM / ENTERPRISE; бесплатная XCODE_FREE_PROGRAM получает 11 из 216 capabilities. Ядро (лог `mac_vnode_check_signature`): «Code has restricted entitlements, but the validation of its code signature failed» — то, что снимает `amfi_get_out_of_my_way=1`.
- Без команды разработки тупик: restricted entitlements → «requires a provisioning profile»; ad-hoc «Sign to Run Locally» вырезает entitlement, и pkd модуль не регистрирует («Unable to get teamId»). `hdiutil attach` на 27 deprecated → приложение использует `diskutil image attach --noMount --plist` (тот же `system-entities[].dev-entry`, но без `/dev/`).
- Проверено по логу: DiskArbitration для образа без таблицы («Partitionless») предлагает модулям, у которых есть `Partitionless` в `FSMediaTypes` (пробовали exfat и msdos) — наша запись в `FSMediaTypes` нужна именно для этого.

## Порядок

0. **Скелет — код готов, собирается Xcode 27.3 без предупреждений; ждёт подпись.** Платная программа: `xcodegen generate` → `open Voltara.xcodeproj` → Team в обоих таргетах → Run. Без неё — план B: Reduced Security + `csrutil disable` + `boot-args amfi_get_out_of_my_way=0x1`, затем `sh Tools/planb.sh` (ad-hoc с entitlements). Отвечает на вопросы:
   1. Запускается ли модуль вообще (System Settings → File System Extensions показывает «Voltara ext4» enabled?) — если capability недоступен для команды, нужен платный Apple Developer Program.
   2. «Open image…» в приложении на `Tests/Fixtures/ext4.img` (whole-disk, без таблицы): срабатывает ли `mountSingleVolume` с `FSPathURLResource("/dev/diskN")` и доходит ли до `probeResource` → `/Volumes/voltara/hello.txt`.
   3. Образ с GPT-таблицей (`hdiutil create -layout GPT` + `dd` ext4.img в slice): монтируется ли slice автоматически через DiskArbitration (`hdiutil attach` без `-nomount`) — тогда приложению останется только `attach`.
   4. Нужен ли модулью App Sandbox (у Apple-модулей есть) и открывается ли `/dev/rdiskN` из расширения без него.
1. **Пакет — ✅.** `swift build`, `swift run voltara-test` (7 проверок), `swift run voltara-ls Tests/Fixtures/ext4.img`.
2. **Клей — ✅ код, ⏳ проверка монтирования (шаг 0).** `Ext4Volume`, приложение.
3. **Физические диски.** Ничего писать не надо, если шаг 0.3 ответил «да»; иначе — personalities/`FSMediaTypes`.
4. **Запись ext4.** Replay jbd2 → запись. Отдельный проект по размеру.
