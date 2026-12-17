# Neptone Settings next to PowerJack and Wind Run

This compares Neptone's Settings with the Settings in PowerJack and Wind Run, page by page.
Each row names a pattern (P1–P12), where it comes from in the reference apps, where Neptone
applies it, and whether it was already there in 9b39405 or changed in this work.

Reference paths are shortened:

- **PJ** = `PowerJack/PowerJack/PowerJack/Features/Settings/Views/`
- **WR** = `wind-run/WindRun/Features/Settings/SettingsView.swift`
- **WR-HR** = `wind-run/WindRun/Features/Coach/HeartRate/HeartRateSettingsSections.swift`
- **NT** = `Neptone/Features/Settings/`

The screenshots come from `SettingsScreenshotUITests`, run on the fake server (launch argument
`--fake-server`) in light (`--lamplight`) and dark (`--observatory`). They are saved as
`<page>-light.png` and `<page>-dark.png` in `/Users/brendon/repos/_scratch/neptone-settings-shots/`.

## Patterns

| ID | Pattern |
|----|---------|
| P1 | The top page is a `Form` with one row per group. Each row is a `NavigationLink(value:)`, and a single `.navigationDestination(for:)` opens every page. |
| P2 | Top-page sections are grouped by purpose: the app for you first, then your data, then help. There are a few short sections and no section headers. |
| P3 | A group row is a `Label` with the title only and a plain SF Symbol in the accent colour. There is no coloured tile. |
| P4 | A setting row is a `Label` with the title over a caption detail line (`VStack(spacing: 2)`, `.caption`, secondary colour), and the icon is in the accent colour. It is used as the label of a Toggle, Picker, NavigationLink or Button. |
| P5 | Every page uses an inline title: `.navigationTitle` plus `.navigationBarTitleDisplayMode(.inline)`. |
| P6 | A section header names the group, and a section footer explains the section or shows a state note. |
| P7 | A choice of one among a few options is a native inline `Picker` with `.labelsHidden()`. The system draws the checkmark, and a footer explains "System". |
| P8 | A value choice puts a trailing menu picker next to a row label that has a detail line. |
| P9 | Forms use the default grouped style and default section spacing, not compact spacing. |
| P10 | Rows that belong together share a card. An unrelated or destructive action gets its own place, and each note stays with its own setting. |
| P11 | The FAQ is a `ScrollView` of cards: footnote topic headers, 20 pt between topics, 8 pt from header to card, corner radius 28, a `.headline` question with a `.tertiary` chevron that rotates, and an answer whose height animates. |
| P12 | Search uses the native `.searchable` field, and `ContentUnavailableView.search` shows when nothing matches. |

## Top page (`settings-top-*.png`)

| ID | Reference | Neptone | Status |
|----|-----------|---------|--------|
| P1 | PJ SettingsView.swift:16-63 | NT/SettingsScreen.swift:53 (one `.navigationDestination`), :78-119 (`NavigationLink(value:)` rows) | Kept from 9b39405 |
| P2 | PJ SettingsView.swift:17-49 | NT/SettingsScreen.swift:78 has Streaming, Downloads, Appearance and Tabs (the app for you). :96 has MediaVault and Sync (your server and data, like PowerJack's Your Data). :114 has FAQ (help). There are no headers. | Changed in this work. It used to be [Appearance, Tabs] [Streaming, Downloads] [NeptoneD, Sync] [FAQ]. |
| P3 | PJ SettingsView.swift:68-80 (SettingsGroupLabel) | NT/SettingsScreen.swift:232 (`SettingsLabel` without a detail) | Kept |
| P5 | PJ SettingsView.swift, every view | NT/SettingsScreen.swift:51 | Kept |
| P9 | Every reference `Form` (none sets `.listSectionSpacing`) | NT/SettingsScreen.swift:270 `settingsForm`, which no longer applies `.listSectionSpacing(.compact)` | Changed |
| P12 | PJ ExerciseSelectionView.swift:88 | NT/SettingsScreen.swift:49 (`.searchable`, drawer always visible) and :46 (`ContentUnavailableView.search`). Results appear in two sections, "Settings" and "FAQ", and each row has its breadcrumb as a P4 detail. The catalog at :178 lists rows in page order. | Kept. Catalog order changed. |
| — | — | The Sync row shows a trailing attention count (NT/SettingsScreen.swift:102) | Deliberate difference: the count is live state, not decoration. Neither reference app has a sync queue. |

## Downloads (`downloads-top-*.png`, `downloads-scrolled-*.png`)

| ID | Reference | Neptone | Status |
|----|-----------|---------|--------|
| P4 | PJ SettingsView.swift:83-101 (SettingsRowLabel), WR:63-74 | NT/DownloadSettings.swift:261 (Download over Cellular toggle), :166 (Auto-Download toggle), :259/:266 (quality rows) | Kept |
| P6 | WR:24-95, WR-HR | NT/DownloadSettings.swift:244-251. Each kind's section header is the kind, and its footer is the cellular note. Storage section: :209-213. | Kept |
| P8 | PJ MyGymSettingsView.swift:23-37 | NT/DownloadSettings.swift:276 `profilePicker` → NT/QualityPicker.swift:68-69 (a menu `Picker` with a `SettingsLabel` label) | Kept |
| P10 | PJ YourDataSettingsView.swift:48-60 | The Storage Limit footer (NT/DownloadSettings.swift:157) now only explains encryption. The usage total appears once, in the Storage footer (:212). | Changed. The usage was shown twice before. |
| Destructive row | PJ YourDataSettingsView.swift (destructive actions) | NT/DownloadSettings.swift:202-205. "Remove All Downloads" uses `SettingsLabel(…, role: .destructive)`, which shows the title and icon in red (NT/SettingsScreen.swift:232), and it keeps its confirmation dialog. | Changed |
| P9 | as above | `settingsForm` | Changed |

## Streaming (`streaming-*.png`)

| ID | Reference | Neptone | Status |
|----|-----------|---------|--------|
| P4 | PJ SettingsRowLabel | NT/StreamingSettings.swift:17 (Stream on Cellular). :76 gives "On Wi-Fi" and "On Cellular" a new detail line: "How it sounds when streaming on Wi-Fi." / "…on mobile data." | Changed (the details are new) |
| P6 | WR:24-95 | NT/StreamingSettings.swift:21 (cellular footer), :30 (per-kind header), :46 (quality footer) | Kept |
| P8 | PJ MyGymSettingsView.swift:23-37 | NT/QualityPicker.swift:68-69 | Kept |
| P9 | as above | `settingsForm` | Changed |

## Appearance (`appearance-*.png`)

| ID | Reference | Neptone | Status |
|----|-----------|---------|--------|
| P7 | PJ AppearanceSettingsView.swift:21-31 | NT/ListeningPreferences.swift:53-60. `Picker("Appearance")` uses `.pickerStyle(.inline)` and `.labelsHidden()`. Each row is a `SettingsLabel` tagged with its `AppAppearance`, and the footer is at :61. It writes the same `@AppStorage("appearance")` key with the same raw values. | Changed. It used to be hand-built Buttons with a drawn checkmark. |
| P5, P9 | as above | :68 `settingsPage`, `settingsForm` | P5 kept, P9 changed |
| — | — | Row names stay "System", "Lamplight" and "Observatory". | Deliberate difference: these are Neptone's theme names. |

## Tabs (`tabs-*.png`)

| ID | Reference | Neptone | Status |
|----|-----------|---------|--------|
| P4 | PJ PersonalizationSettingsView.swift (toggles with detail) | NT/ListeningPreferences.swift:103 | Kept |
| P6 | PJ Personalization footers | NT/ListeningPreferences.swift:107 | Kept |
| P9 | as above | `settingsForm` | Changed |

## FAQ (`faq-*.png`)

| ID | Reference | Neptone | Status |
|----|-----------|---------|--------|
| P11 | PJ FAQView.swift, LayoutMetrics (sectionSpacing 20, compactSpacing 8, curvedCornerRadius 28) | NT/SettingsFAQ.swift:107 `ScrollView`. Topics are 20 pt apart (:109) with 16 pt outer padding (:121). Headers are `.footnote` with `.isHeader` (:141, :144). Cards have radius 28 (:157), and dividers are inset 16 (:149-151). Questions use `.headline` (:179) with a `.tertiary` chevron (:186) that rotates (:187), and rows have 16 pt padding (:190). The answer uses height 0/nil plus opacity (:205), in body font and secondary colour. | Changed. It used to have 24/20/12 spacing, radius 18, medium body questions and an accent chevron. |
| P12 | PJ ExerciseSelectionView.swift:88 | NT/SettingsFAQ.swift:131 (`.searchable`) and :111 (`ContentUnavailableView.search`) | Kept |
| P5 | as above | `settingsPage("FAQ")` | Kept |

## MediaVault and Sync

| ID | Reference | Neptone | Status |
|----|-----------|---------|--------|
| P5 | as above | NT/AccountSettings.swift:215 `.settingsPage(SettingsCopy.server)`, which shows the title "MediaVault" | Changed (renamed) |
| P6 | WR iCloud Sync footers (SettingsView.swift:63-95) | NT/AccountSettings.swift:123 `message(for:)` supplies the footer note for each signed-out state | Kept. The copy is new. |
| P4 | PJ SettingsRowLabel | NT/AccountSettings.swift:246 and NT/SyncSettings.swift:214 (`SettingsLabel(SettingsCopy.signIn, …)`) | Kept |

## Deliberate differences

- **Theme palette instead of system colours (A1).** Neptone keeps its Lamplight/Observatory palette, mapped role for role:
  - systemGroupedBackground → `theme.background`
  - secondarySystemGroupedBackground → `theme.surface`
  - accent → `theme.accent`
  - primary → `theme.foreground`
  - secondary → `theme.secondary`
  - separators → `theme.border`

  Light and dark both come from `NeptoneTheme(colorScheme)` (`settingsForm` and `settingsRows`, NT/SettingsScreen.swift:270-281). Every other Neptone screen uses this palette.
- **Search on the top page and the FAQ (A2).** PowerJack's Settings has no search field. Neptone keeps the native field from 9b39405 because its FAQ and settings catalog are long enough to search.
- **Sync attention count.** This is live state on the Sync row. There is no equivalent in the references.
- **The names Lamplight and Observatory** are Neptone's own theme names.

## Rename: NeptoneD → MediaVault, and "Sign into MediaVault"

- **Settings:**
  - The top-page row and the account page title read "MediaVault" (`SettingsCopy.server`).
  - Every sign-in prompt reads "Sign into MediaVault" (`SettingsCopy.signIn`): the signed-out button, the sheet title, the Sync button, and the final confirm button (`signInConfirm`). While busy, that button reads "Signing into MediaVault…".
  - The done row reads "Signed into <real server name>".
  - The search catalog, the FAQ question ("How do I sign into MediaVault?") and its answer, and the footer, dialog and error texts all use the same wording.
  - Keywords still include "neptoned", so searching for the old name finds the row.
- **Library and podcast search** (user decision `also_library`):
  - The empty state reads "Sign into MediaVault to see your …", and its button reads "Sign into MediaVault".
  - The status title "Not signed in" stays.
  - Podcast search says "your MediaVault catalog".
- **Shared strings that show in Settings:** the enrollment parse error, the transport errors, the enrollment failure, the server download reasons, "Not connected to MediaVault.", the revoked fallback name, and the fake server name ("Fake MediaVault").
- **Not renamed:** code identifiers (for example `signInToNeptoneD`), stored keys and values, bundle ids, the Go transport, and real server names from a sign-in code or account, which show exactly as received.
- **Display-time mapping for text already saved** (`Neptone/Core/LegacyBranding.swift`):
  - The five app messages older versions saved in a download's `failureReason` show with "MediaVault".
  - A `revoked:NeptoneD` marker, the old fallback, shows as "removed from MediaVault".
  - Nothing stored is rewritten.
  - **Accepted trade-off:** a real server named exactly "NeptoneD" that revoked this iPhone can't be told apart from the fallback in the stored marker, so its removal notice says MediaVault. Once you sign into it again, its real name shows everywhere.
