# Neptone Settings next to PowerJack and Wind Run

This compares Neptone's Settings with the Settings in PowerJack and Wind Run, page by page.
Each row names a pattern (P1–P12), where it comes from in the reference apps, where Neptone
applies it, whether it was already there in 9b39405 or changed in this work, and which
screenshot shows it.

Reference paths are shortened:

- **PJ** = `PowerJack/PowerJack/PowerJack/Features/Settings/Views/`
- **WR** = `wind-run/WindRun/Features/Settings/SettingsView.swift`
- **WR-HR** = `wind-run/WindRun/Features/Coach/HeartRate/HeartRateSettingsSections.swift`
- **NT** = `Neptone/Features/Settings/`

The screenshots come from `SettingsScreenshotUITests` (`NeptoneUITests/SettingsScreenshotUITests.swift`),
run on the fake server (launch argument `--fake-server`) in light (`--lamplight`) and dark
(`--observatory`). They are saved in `/Users/brendon/repos/_scratch/neptone-settings-shots/`.
In the Screenshot column, `X-{light,dark}.png` means both `X-light.png` and `X-dark.png`.
"Not captured" marks a state that the 14 screenshots don't show, together with the reason.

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

P9 applies to every page built from a `Form`. All of them use the shared `settingsForm(_:)`
modifier at NT/SettingsScreen.swift:270. It applies `.formStyle(.grouped)` and no longer
applies `.listSectionSpacing(.compact)`. The FAQ is a `ScrollView`, not a `Form`, so P9 doesn't
apply there; P11 sets its spacing instead.

## Top page

| ID | Reference | Neptone | Status | Screenshot |
|----|-----------|---------|--------|------------|
| P1 | PJ SettingsView.swift:16-63 | NT/SettingsScreen.swift:53 (one `.navigationDestination`), :78-119 (`NavigationLink(value:)` rows) | Kept from 9b39405 | `settings-top-{light,dark}.png` |
| P2 | PJ SettingsView.swift:17-49 | NT/SettingsScreen.swift:78 has Streaming, Downloads, Appearance and Tabs. :96 has MediaVault and Sync. :114 has FAQ. There are no headers. | Changed. It used to be [Appearance, Tabs] [Streaming, Downloads] [NeptoneD, Sync] [FAQ]. | `settings-top-{light,dark}.png` |
| P3 | PJ SettingsView.swift:68-80 (SettingsGroupLabel) | NT/SettingsScreen.swift:232 (`SettingsLabel` without a detail), used at :78-119 | Kept | `settings-top-{light,dark}.png` |
| P5 | PJ SettingsView.swift, every view | NT/SettingsScreen.swift:51 | Kept | `settings-top-{light,dark}.png` |
| P9 | Every reference `Form` (none sets `.listSectionSpacing`) | NT/SettingsScreen.swift:43 (`settingsForm`) → :270 | Changed (compact spacing removed) | `settings-top-{light,dark}.png` |
| P12 | PJ ExerciseSelectionView.swift:88 | The search field is at NT/SettingsScreen.swift:49 (`.searchable`, drawer always visible). | Kept | `settings-top-{light,dark}.png` (the field is visible) |
| P12 | PJ ExerciseSelectionView.swift:88 | Search results and the empty state are at NT/SettingsScreen.swift:46 (`ContentUnavailableView.search`). Results appear in two sections, "Settings" and "FAQ", and each row has its breadcrumb as a P4 detail. The catalog at :178 lists rows in page order. | Kept. Catalog order changed. | Not captured: the screenshots don't type a search. `SettingsUITests.testSettingsSearchFindsDownloads` covers it. |
| — | — | The Sync row shows a trailing attention count (NT/SettingsScreen.swift:102). | Deliberate difference: the count is live state, not decoration. Neither reference app has a sync queue. | Not captured: the fake server has nothing pending, so no count shows. |

## Downloads

| ID | Reference | Neptone | Status | Screenshot |
|----|-----------|---------|--------|------------|
| P4 | PJ SettingsView.swift:83-101 (SettingsRowLabel), WR:63-74 | NT/DownloadSettings.swift:261 (Download over Cellular toggle), :259 (Download Quality), :154 (Storage Limit) | Kept | `downloads-top-{light,dark}.png` |
| P4 | as above | NT/DownloadSettings.swift:166 (Auto-Download New Episodes toggle) | Kept | `downloads-scrolled-{light,dark}.png` |
| P6 | WR:24-95, WR-HR | NT/DownloadSettings.swift:244-251. Each kind's section header is the kind, and its footer is the cellular note. | Kept | `downloads-top-{light,dark}.png` (Music); `downloads-scrolled-{light,dark}.png` (later kinds) |
| P6 | WR:24-95 | NT/DownloadSettings.swift:209-213. The Storage section has a header and the usage footer "Using … in all." | Kept | `downloads-scrolled-{light,dark}.png` |
| P8 | PJ MyGymSettingsView.swift:23-37 | NT/DownloadSettings.swift:276 `profilePicker` → NT/QualityPicker.swift:68-69 (a menu `Picker` with a `SettingsLabel` label) | Kept | `downloads-top-{light,dark}.png` |
| P8 | as above | The Cellular Quality row (NT/DownloadSettings.swift:266) appears only when Download over Cellular is on. | Kept | Not captured: cellular downloads are off by default. `SettingsPlanUITests.testDownloadOverCellularIsChosenPerKind` covers it. |
| P10 | PJ YourDataSettingsView.swift:48-60 | The Storage Limit footer (NT/DownloadSettings.swift:157) now only explains encryption. The usage total appears once, in the Storage footer (:212). | Changed. The usage was shown twice before. | `downloads-top-{light,dark}.png` (Storage Limit footer); `downloads-scrolled-{light,dark}.png` (Storage footer) |
| Destructive row | PJ YourDataSettingsView.swift:48-60 (the destructive action has its own card) | NT/DownloadSettings.swift:202-205. "Remove All Downloads" uses `SettingsLabel(…, role: .destructive)` (red title and icon, NT/SettingsScreen.swift:232) and keeps its confirmation dialog (:235-240). | Changed | `downloads-scrolled-{light,dark}.png`. The fake server has no downloads, so the row shows disabled. |
| P5 | as above | NT/DownloadSettings.swift:230 (`settingsPage("Downloads")` → NT/SettingsScreen.swift:283) | Kept | `downloads-top-{light,dark}.png` |
| P9 | as above | NT/DownloadSettings.swift:229 (`settingsForm`) → NT/SettingsScreen.swift:270 | Changed | `downloads-top-{light,dark}.png`, `downloads-scrolled-{light,dark}.png` |

## Streaming

| ID | Reference | Neptone | Status | Screenshot |
|----|-----------|---------|--------|------------|
| P4 | PJ SettingsView.swift:83-101 | NT/StreamingSettings.swift:17 (Stream on Cellular toggle with a detail line) | Kept | `streaming-{light,dark}.png` |
| P4 | as above | At NT/StreamingSettings.swift:76, "On Wi-Fi" and "On Cellular" get a new detail line: "How it sounds when streaming on Wi-Fi." or "…on mobile data." | Changed (the details are new) | `streaming-{light,dark}.png` |
| P6 | WR:24-95 | NT/StreamingSettings.swift:21 (cellular footer), :30 (per-kind header), :46 (quality footer) | Kept | `streaming-{light,dark}.png` (header and cellular footer). The quality footer is below the fold and not captured. |
| P8 | PJ MyGymSettingsView.swift:23-37 | NT/QualityPicker.swift:68-69 | Kept | `streaming-{light,dark}.png` |
| P5 | as above | NT/StreamingSettings.swift:55 | Kept | `streaming-{light,dark}.png` |
| P9 | as above | NT/StreamingSettings.swift:54 (`settingsForm`) → NT/SettingsScreen.swift:270 | Changed | `streaming-{light,dark}.png` |

## Appearance

| ID | Reference | Neptone | Status | Screenshot |
|----|-----------|---------|--------|------------|
| P7 | PJ AppearanceSettingsView.swift:21-31 | NT/ListeningPreferences.swift:53-60. `Picker("Appearance")` uses `.pickerStyle(.inline)` and `.labelsHidden()`. Each row is a `SettingsLabel` tagged with its `AppAppearance`, and the footer is at :61. It writes the same `@AppStorage("appearance")` key with the same raw values. | Changed. It used to be hand-built Buttons with a drawn checkmark. | `appearance-{light,dark}.png` (the light shot ticks Lamplight, the dark shot ticks Observatory) |
| P5 | as above | NT/ListeningPreferences.swift:68 | Kept | `appearance-{light,dark}.png` |
| P9 | as above | NT/ListeningPreferences.swift:67 (`settingsForm`) → NT/SettingsScreen.swift:270 | Changed | `appearance-{light,dark}.png` |
| — | — | The rows are still named "System", "Lamplight" and "Observatory". | Deliberate difference: these are Neptone's theme names. | `appearance-{light,dark}.png` |

## Tabs

| ID | Reference | Neptone | Status | Screenshot |
|----|-----------|---------|--------|------------|
| P4 | PJ PersonalizationSettingsView.swift (toggles with detail) | NT/ListeningPreferences.swift:103 | Kept | `tabs-{light,dark}.png` |
| P6 | PJ Personalization footers | NT/ListeningPreferences.swift:107 | Kept | `tabs-{light,dark}.png` |
| P5 | as above | NT/ListeningPreferences.swift:114 | Kept | `tabs-{light,dark}.png` |
| P9 | as above | NT/ListeningPreferences.swift:113 (`settingsForm`) → NT/SettingsScreen.swift:270 | Changed | `tabs-{light,dark}.png` |

## FAQ

| ID | Reference | Neptone | Status | Screenshot |
|----|-----------|---------|--------|------------|
| P11 | PJ FAQView.swift, LayoutMetrics (sectionSpacing 20, compactSpacing 8, curvedCornerRadius 28) | NT/SettingsFAQ.swift:107 `ScrollView`. Topics are 20 pt apart (:109) with 16 pt outer padding (:121). Headers are `.footnote` with `.isHeader` (:141, :144). Cards have radius 28 (:157), and dividers are inset 16 (:149-151). Questions use `.headline` (:179) with a `.tertiary` chevron (:186), and rows have 16 pt padding (:190). | Changed. It used to have 24/20/12 spacing, radius 18, medium body questions and an accent chevron. | `faq-{light,dark}.png` |
| P11 | as above | The chevron rotates (NT/SettingsFAQ.swift:187), and the answer opens with height 0/nil plus opacity (:205), in body font and secondary colour. | Changed | Not captured: the screenshots show every question closed. |
| P12 | PJ ExerciseSelectionView.swift:88 | NT/SettingsFAQ.swift:131 (`.searchable`) | Kept | `faq-{light,dark}.png` (the field is visible) |
| P12 | as above | NT/SettingsFAQ.swift:111 (`ContentUnavailableView.search`) | Kept | Not captured: the screenshots don't type a search. |
| P5 | as above | `settingsPage("FAQ")` (NT/SettingsFAQ.swift:132) | Kept | `faq-{light,dark}.png` |
| P9 | as above | Doesn't apply. The FAQ is a `ScrollView` (:107), not a `Form`, which matches PowerJack's FAQView. Its spacing comes from P11. | Not applicable | — |

## MediaVault and Sync

These pages aren't among the 14 required screenshots, so every row reads "Not captured". The
UI tests open them: `SettingsPlanUITests.testDeviceAndCertificateDetails`, `SignInUITests` and
`FreshInstallUITests`.

| ID | Reference | Neptone | Status | Screenshot |
|----|-----------|---------|--------|------------|
| P5 | as above | NT/AccountSettings.swift:215 `.settingsPage(SettingsCopy.server)` gives the title "MediaVault". | Changed (renamed) | Not captured |
| P6 | WR iCloud Sync footers (SettingsView.swift:63-95) | NT/AccountSettings.swift:123 `message(for:)` gives the footer note for each signed-out state. | Kept. The copy is new. | Not captured |
| P4 | PJ SettingsView.swift:83-101 | NT/AccountSettings.swift:246 and NT/SyncSettings.swift:214 (`SettingsLabel(SettingsCopy.signIn, …)`) | Kept | Not captured |
| P9 | as above | NT/AccountSettings.swift:214 and :290 (Account and the sign-in sheet), NT/SyncSettings.swift:289 (`settingsForm`) → NT/SettingsScreen.swift:270 | Changed | Not captured |

## Deliberate differences

- **Theme palette instead of system colours (A1).** Neptone keeps its Lamplight/Observatory palette, mapped role for role:
  - systemGroupedBackground → `theme.background`
  - secondarySystemGroupedBackground → `theme.surface`
  - accent → `theme.accent`
  - primary → `theme.foreground`
  - secondary → `theme.secondary`
  - separators → `theme.border`

  Light and dark both come from `NeptoneTheme(colorScheme)` (`settingsForm` and `settingsRows`, NT/SettingsScreen.swift:270-281). Every other Neptone screen uses this palette. Compare any `-light` shot with its `-dark` shot.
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
- **Shared strings that show in Settings:** the enrollment parse error, the transport errors, the enrollment failure ("Signing into MediaVault failed: <message>"), the server download reasons, "Not connected to MediaVault.", the revoked fallback name, and the fake server name ("Fake MediaVault").
- **Not renamed:** code identifiers (for example `signInToNeptoneD`), stored keys and values, bundle ids, the Go transport, and real server names from a sign-in code or account, which show exactly as received.
- **Display-time mapping for text already saved** (`Neptone/Core/LegacyBranding.swift`):
  - The five app messages older versions saved in a download's `failureReason` show with "MediaVault".
  - A `revoked:NeptoneD` marker (the old fallback) shows as "removed from MediaVault".
  - Nothing stored is rewritten.
  - **Accepted trade-off:** a real server named exactly "NeptoneD" that revoked this iPhone can't be told apart from the fallback in the stored marker, so its removal notice says MediaVault. Once you sign into it again, its real name shows everywhere.
