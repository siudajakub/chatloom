# client/ — reguły dla agentów

Najpierw przeczytaj `docs/DEVELOPMENT.md` (izolowany toolchain, jedna operacja Flutter naraz). Bez commitów, wdrożeń i prawdziwych wiadomości bez zlecenia.

## Układ

Aplikacja Flutter jest w `app/`, usługi w `server/`, dokumentacja w `docs/`. Komendy aplikacji uruchamiaj z `app/`; ścieżki `lib/`, `test/`, `scripts/`, `android/`, `macos/`, `packages/` w tym pliku i w `docs/` liczą się od `app/`.

## Platformy i gałąź

Android i macOS rozwijamy razem na `main`. Wspólna aplikacja pozostaje w `lib/`
i `packages/`; projekty natywne w `android/` oraz `macos/`. Skrypty wydania są
w `scripts/android/` i `scripts/macos/`, natywne testy macOS w `integration_test/macos/`.
Mapa i komendy: `docs/README.personal.md`, `app/android/README.personal.md`, `app/macos/README.personal.md`.
Nie twórz osobnych trwałych gałęzi ani kopii wspólnego klienta dla platform.

## UI

Każda zmiana UI w `client/` przestrzega [`docs/DESIGN.md`](docs/DESIGN.md) (Notion dark v2).

- Importuj `package:chatloom/ui/notion/notion.dart`. Kolory i typografia z `context.notion`, odstępy/promienie/rozmiary z `NotionSpace`, `NotionRadius`, `NotionSize`, `NotionType`.
- Nowe ekrany składaj z prymitywów: `NotionScaffold`, `NotionSectionHeader`, `NotionListRow`, `NotionButton`, `showNotionDialog`, `showNotionSheet`, `NotionEmptyState`, `NotionTextField`. Mapowanie "zamiast X użyj Y" jest w DESIGN.md.
- Bez `Color(0x…)`, `Colors.*` (poza `transparent`), liczbowych `fontSize`/`EdgeInsets`/`circular()` poza `lib/ui/notion/`. Brakujący token albo prymityw dodaj w `lib/ui/notion/` z goldenem, nie lokalnie w ekranie.
- Język docka (szkło, hairline, pigułki, zaokrąglenia) obowiązuje wszędzie; nic nie jest kwadratowe (`NotionRadius`/`NotionShapes`, lint `square-corner`). Blur tylko na stałych paskach (nagłówek, dock, composer) i ustalonych nakładkach (menu, popover, dialog, arkusz) przez `NotionGlassSurface`/`NotionGlassBar`/`NotionGlassPanel`/`NotionGlassPill`; nigdy surowy `BackdropFilter`, nigdy blur w przewijanej treści (wiersze, bąble, karty, kafelki) i nigdy animowany.
- Brak stylu komponentu Material naprawiaj w `lib/ui/notion/notion_theme.dart`, nie inline.
- Nie przepisuj masowo starych ekranów przy okazji innej zmiany.

## Ruch (motion)

Pełne API i przykłady: sekcja "Motion" w [`docs/DESIGN.md`](docs/DESIGN.md).

- Tokeny czasu i krzywych tylko z `NotionMotion` (`instant/quick/short/medium/long`, `standard/emphasized/exitFast`, sprężyny `snappy/smooth/bouncy`); bez `Duration(milliseconds: …)` w argumentach `duration:` (lint `motion-duration`).
- Ekrany nie importują `flutter_animate` ani `skeletonizer` (lint `motion-import`); używają prymitywów: `NotionPressable`, `NotionEntrance` + `NotionEntranceScope`, `NotionFadeThrough`, `NotionMorphSwitcher`, `NotionAnimatedCount`, `NotionSizeReveal`, `NotionPop`, `NotionRowHighlight`, `NotionSkeleton`, `NotionDelayedSpinner`, `NotionTypingDots`, `NotionPulse`, `showNotionCustomDialog`, `showNotionPopover`, `showNotionSheet`.
- Tylko transform i opacity; bez animowanego bluru i szkła; brak animacji elementów budowanych przy przewijaniu (stagger tylko pierwszego ekranu, maks. 10).
- Każda animacja jednorazowa kończy się tożsamością; pętle stają przy `TickerMode` off i reduced motion; reduced motion sprawdzaj wyłącznie przez `NotionMotion.reduced(context)`.
- Sprężystość (bounce) tylko na badge'ach, reakcjach, przycisku wysyłania i ikonach pustych stanów. Haptyka tylko przez `NotionHaptics.send()`/`.longPress()`/`.selection()` (wybór podczas przesuwania palcem); na Androidzie jak Messenger: klik przy wysłaniu, systemowe `LONG_PRESS` przy przytrzymaniu, wyraźny tick `CONTEXT_CLICK` przy wyborze. Start i blokada nagrania są bez haptyki.
- Brak timerów w animacjach (`Future.delayed`, `Timer`, `Animate(delay:)`): psują testy (pending timers).

## Przed oddaniem zmiany UI

```sh
cd app
rtk python3 scripts/check-design-tokens.py
rtk python3 scripts/flutter-queue.py analyze lib
rtk python3 scripts/verify-notion-ui.py --capture-dir /tmp/notion-captures
```

Linie `NEW` z lintu to Twój nowy dług; usuń je. Zmieniony golden to zmiana wizualna: obejrzyj PNG i opisz ją w raporcie.
