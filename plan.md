# Voltara Disk

Монтирование ext2/3/4 на macOS через FSKit — без kext и macFUSE. Swift 6, SwiftUI, SwiftPM.
Дальше — NTFS на запись; FAT32/exFAT не делаем (macOS монтирует их сам — на этой машине это FSKit-модули `com.apple.fskit.msdos`/`exfat`).

## Что вырезано

| Было в плане | Вердикт |
|---|---|
| FAT32, exFAT | Родные FSKit-модули Apple (r/w). Пользы ноль. Конфликт исключён: наш `probeResource` отвечает `.notRecognized` без ext-magic, `FSMediaTypes` объявлены только для Linux-разделов. |
| NTFS | Read-only дублирует системный. Нужна только запись — самое дорогое здесь (журнал, `$MFT`, `$Bitmap`, индексы). После ext4. |
| «Общие механизмы: метаданные, каталоги, кэш, блокировки, журналирование» | Не проектируем. У ФС общего только `BlockDevice`. Кэш — когда профайлер скажет. Журнал — свой у каждой ФС. |
| Настройки, уведомления | Настройки — в System Settings → File System Extensions (система). Уведомлений нет. |
| GPT/MBR парсер | Не нужен: ядро режет диск, `FSBlockDeviceResource` приходит готовым slice'ом. |

## Структура

```
Package.swift                    SwiftPM, Swift 6, ноль зависимостей; product: VoltaraCore
Sources/
  VoltaraCore/                   читатель и писатель ФС; не знает ни про FSKit, ни про UI
    BlockDevice.swift            protocol BlockDevice/WritableBlockDevice, FileBlockDevice (pread/pwrite), AlignedBlockDevice (поверх секторных устройств)
    Ext4.swift                   чтение ext2/3/4: superblock → group desc → inode → extents/indirect → dirent; path walk
    Ext4Writer.swift             транзакции (кэш блоков, откат), суперблок/дескрипторы, битмапы и inode-аллокаторы, CRC
    Ext4Files.swift              extent-деревья, indirect-блоки, write/truncate, setMode/setTimes
    Ext4Dirs.swift               каталоги (переписывание блоков) и namespace: create/mkdir/symlink/link/unlink/rmdir/rename
    Ext4Journal.swift            jbd2: replay, descriptor/data/commit, checkpoint (legacy и checksum v3)
    Crc32c.swift                 CRC32C в конвенции Linux/e2fsprogs
  VoltaraFS/                     модуль FSKit (V1-протоколы, macOS 15.4+; Apple-модули на 27.2 собраны на них же)
    Ext4Extension.swift          @main, UnaryFileSystemExtension (только для appex, исключён из SwiftPM-таргета)
    Ext4FileSystem.swift         Ext4FileSystem (probe/load/unload/check), Ext4Volume: FSVolume (Operations + ReadWrite + PathConf), Ext4Item
  VoltaraApp/VoltaraApp.swift    SwiftUI: список ext-томов, «Open image…» (hdiutil attach -nomount → FSClient.mountSingleVolume), Eject
  voltara-ls/                    CLI: `voltara-ls <image|/dev/rdiskNsM> [path]` — дерево без FSKit
  voltara-test/                  проверки: `swift run voltara-test`, exit 1 при провале (14 тестов; оракул — e2fsck)
Tests/Fixtures/                  ext4.img (8M, extents/64bit/csum, 999 файлов, symlink'и), ext3.img (2M, indirect blocks); в git их нет: `brew install e2fsprogs && sh Tests/Fixtures/make.sh`
project.yml → Voltara.xcodeproj  `xcodegen generate`; таргеты Voltara.app + VoltaraFS.appex (entitlements и Info.plist в App/)
plan.md
```

Решения:
- **Запись.** Каждая операция = одна транзакция jbd2 (дескриптор + данные + commit), сразу чекпоинтованная: между операциями журнал чист, сбой теряет только операцию в полёте; replay при открытии. Неудавшаяся операция откатывается в памяти (`transaction`), на диске остаётся прежнее состояние. Данные файла пишутся до метаданных (ordered). Оракул — `e2fsck -fn` после каждой операции, формат журнала — тем, что e2fsck сам replay'ит наши транзакции (legacy и checksum v3).
- **Extent-деревья** перестраиваются целиком из плоского списка на каждую операцию (потолец: скорость на фрагментированных файлах → тогда инкрементальная вставка). **Каталоги** тоже переписываются целиком, линейно: htree-индекс отбрасывается, Linux это допускает, `e2fsck -D` вернёт. Dirent-tail 12 байт (dirent-подобная запись: inode 0, rec_len 12, name_len 0, ftype 0xDE, crc32c) обязателен на metadata_csum.
- `FSItemID` = номер inode; один `FSItem` на inode (кэш в `Ext4Volume`, reclaim чистит; после каждой правки кэш-элемент заменяется — ядро может держать старый объект, `getAttributes` отвечает по текущему состоянию). Удалённый файл освобождается в `reclaimItem` (`unlink(keepInode: true)` → `release`). `Ext4` — неизменяемый `Sendable` struct, без кэшей.
- Парсинг — `loadUnaligned` + насыщающая арифметика (`clampedTimes`/`clampedPlus`): мусор на диске даёт ошибку, не крэш.
- Каталоги читаются линейно по блокам, htree-индекс пропускается эвристикой (блок, начинающийся с `inode == 0` и `rec_len == blockSize`). Lookup перечитывает каталог целиком — кэш по inode, если станет медленно.
- Probe: `.usable` если читается; `.recognized` если ext с неподдерживаемыми фичами; иначе `.notRecognized`. Грязный журнал replay'ится при load (запись невозможна — only если ресурс не writable, тогда монтируемся read-only).
- Данные файла идут через `read(from:at:length:into:)` поверх `Ext4.read()`. Kernel-Offloaded I/O (extent'ы напрямую ядру) — если профайлер покажет.
- `FSBlockDeviceResource` принимает только секторные чтения → `AlignedBlockDevice(base: FSKitReader, sector: physicalBlockSize)`. `FSPathURLResource` (файл образа или `/dev/*` из приложения) → `FileBlockDevice`.
- Физические диски: то же самое, `FSMediaTypes` в Info.plist перечисляют GPT GUID `0FC63DAF-8483-4772-8E79-3D69D8477DE4`, MBR-тип `Linux` (0x83) и `Partitionless`.

## Факты по FSKit (проверено на этой машине: macOS 27.2.1, SDK 27.2)

- Точка расширения: `EXAppExtensionAttributes.EXExtensionPointIdentifier = com.apple.fskit.fsmodule`. Personalities: `FSPersonalities.<имя>.FSName/FSSubType`, `FSShortName` = `statfs.f_fstypename`. Образец — `/System/Library/ExtensionKit/Extensions/com.apple.fskit.msdos.appex/Contents/Info.plist`.
- Entitlements: модуль — `com.apple.developer.fskit.fsmodule`; клиент `FSClient.mountSingleVolume` (27.0+) — `com.apple.developer.fskit.mount`. Оба restricted: ad-hoc подпись → `Killed: 9` («code has restricted entitlements»). Значит без Xcode + команды разработки модуль не запустить; `sudo mount -t ext4` тоже не путь — `fskitd`: «Attempt to start non-Apple extension on behalf of root».
- V1-протоколы (`FSVolume.Operations`, `ReadWriteOperations`, `PathConfOperations`, `FSUnaryFileSystemOperations`, `FSManageableResourceMaintenanceOperations`) помечены deprecated в 27, но Apple-модули на 27.2 собраны на них. `startCheck` обязателен: без «пройденной проверки» блочное устройство не монтируется.
- Command Line Tools: нет XCTest/swift-testing, нет SwiftUI-макросов (`@State`, `@Observable`) → приложение на `ObservableObject`/`@StateObject`, проверки самописные. С Xcode можно вернуть.
- `mke2fs -d` не строит htree-каталоги; `e2fsck -fDy` строит — так получен тестовый htree-образ.
- Свершено из исходников e2fsprogs 1.47.4 (`/tmp/e2fsprogs-1.47.4`, lib/ext2fs/csum.c, kernel-jbd.h, e2fsck/recovery.c): crc32c без инверсии; seed = crc32c(uuid); superblock = crc32c(~0, [0, 0x3FC)); group desc = crc32c(seed, le32(group), дескриптор с обнулённым 0x1E); bitmap'ы = seed + весь блок / ceil(ipg/8); inode = seed + le32(ino) + le32(gen) + inode с обнулёнными csum-полями. **Хай-половины 64-битных дескрипторов**: `bg_itable_unused_hi` на 0x32 (не +0x20), `bg_block_bitmap_csum_hi` на 0x38, `bg_inode_bitmap_csum_hi` на 0x3A; остальное +0x20. Extent-корень в inode — eh_max 4 без tail'а; блоки — 340 с tail-ом на 12+340·12. Журнал: теги legacy 8/12 байт с uuid после первого, csum3 — 16 байт, crc32c(uuid+seq+block); commit — crc32c(uuid+block) с обнулённым h_chksum[0], type 4; s_checksum журнала — crc32c(~0, 1024 байта) на 0xFC. Dirent tail — 12 байт (`ext4_dir_entry_tail`), dx_tail htree-корня — 8. `e2fsck -fn` не replay'ит журнал, `-fy` — replay'ит (и заодно реиндексирует каталоги).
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
1. **Пакет — ✅.** `swift build`, `swift run voltara-test` (14 проверок), `swift run voltara-ls Tests/Fixtures/ext4.img`.
2. **Клей — ✅ код (чтение и запись), ⏳ проверка монтирования (шаг 0).** `Ext4Volume`, приложение.
3. **Физические диски.** Ничего писать не надо, если шаг 0.3 ответил «да»; иначе — personalities/`FSMediaTypes`.
4. **Запись ext4 — ✅.** `Ext4Writer` (1583 строки ядра всего): create/write/truncate/mkdir/symlink/link/rename/unlink/rmdir, extents + indirect, журнал legacy/csum3 с replay, откат, crash-after-commit. 14 проверок, e2fsck чист. Дальше — xattr (Finder кладёт `com.apple.*` при копировании; без них копирование работает, атрибуты теряются) и htree-вставка (half_md4), если большие каталоги окажутся медленными на Linux.
