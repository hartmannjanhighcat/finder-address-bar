<div align="center">

# Adresní řádek pro Finder

**Editovatelný adresní řádek z Průzkumníka Windows v každém okně Finderu na macOS.**<br>
Napíšete nebo vložíte cestu, stisknete Enter a okno na ni přejde.

[![macOS 13 nebo novější](https://img.shields.io/badge/macOS-13%2B-555?logo=apple&logoColor=white)](#požadavky)
[![Licence MIT](https://img.shields.io/github/license/Thominho/finder-address-bar?label=licence&color=555)](LICENSE)

[English](README.md) · **Čeština**

</div>

<br>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/subfolders-dark.gif">
    <img src="docs/subfolders-light.gif" alt="Adresní řádek v okně Finderu: › za složkou nabídne její podsložky a výběrem do nich přejdete">
  </picture>
</p>

## Instalace

Toto je fork aplikace [Finder Address Bar od Thominho](https://github.com/Thominho/finder-address-bar). Pro sestavení na vlastním Macu nainstalujte Xcode nebo Command Line Tools (`xcode-select --install`). Před spuštěním forku ukončete původní aplikaci, aby se adresní řádky nezobrazovaly dvakrát.

Pro Liquid Glass na podporovaných verzích macOS použijte SDK macOS 26 nebo novější. Ostatní sestavení používají zaoblený materiál AppKit.

```bash
git clone https://github.com/hartmannjanhighcat/finder-address-bar.git
cd finder-address-bar
./build.sh
open FinderPathBarFork.app
```

Sestavením vznikne lokálně podepsaná aplikace `FinderPathBarFork.app` s vlastním nastavením. Můžete ji přesunout do složky Aplikace. Při aktualizaci fork ukončete, stáhněte aktuální zdrojový kód a spusťte znovu `./build.sh`. Pokud jste aplikaci přesunuli do složky Aplikace, zkopírujte tam novou verzi.

## K čemu to je

Finder ukáže, kde jste, ale nedovolí jednoduše napsat, kam chcete. Vestavěné *Přejít do složky* (⇧⌘G) je dialog, který musíte pokaždé otevřít, a řádek cesty dole v okně se nedá upravovat. Kdo přešel z Windows nebo celý den kopíruje cesty z terminálu, chatu a dokumentace, tomu adresní řádek chybí.

## Co umí

### Napište, kam chcete

Stiskněte <kbd>⌘</kbd> <kbd>L</kbd> nebo klikněte do prázdného místa v řádku a napište nebo vložte cestu. Při psaní se nabízejí návrhy; <kbd>Tab</kbd> nebo kliknutí doplní, <kbd>Enter</kbd> přejde.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/typing-dark.gif">
    <img src="docs/typing-light.gif" alt="⌘L, napsat in, vybrat Invoices 2026 z návrhů">
  </picture>
</p>

- Rozumí `~`, `..`, `file://`, cestám v uvozovkách i `Moje\ složka` ze shellu.
- Diakritika není potřeba: `ucetnictvi` najde `Účetnictví`.
- Soubory se otevřou ve své aplikaci, aplikace se spustí, `\\server\sdileni` se otevře jako `smb://`, webové adresy v prohlížeči.

### Proklikejte se cestou

Cesta se ukazuje jako názvy složek; kliknutím do složky přejdete. **›** za složkou nabídne její podsložky, jako v Průzkumníku Windows, a **…** na začátku nabídne složky, které se nevešly. <kbd>⌘</kbd>-klik nebo kliknutí prostředním tlačítkem otevře složku v novém okně.

### Práce se složkami

Soubory přetažené na název složky se do ní přesunou, stejně jako na řádku cesty Finderu. S <kbd>⌥</kbd> se místo toho zkopírují.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/drop-dark.gif">
    <img src="docs/drop-light.gif" alt="Přetažení old-banner.png na Projects v adresním řádku ho tam přesune">
  </picture>
</p>

- Pravým tlačítkem na název složky ji otevřete v novém okně, v terminálu nebo ve VS Code, případně zkopírujete její cestu.
- Napište `cmd` nebo `terminal` a v aktuální složce se otevře terminál, `code` otevře VS Code.

### Nepřekáží

- Každé okno má vlastní řádek, který se s oknem přesouvá a mění velikost.
- Žádná injektáž kódu, SIP zůstává zapnutá. Jediné oprávnění je *Automatizace → Finder*; žádné Zpřístupnění ani Nahrávání obrazovky.
- K dispozici v češtině a angličtině.

## Ovládání

| Co udělat | K čemu |
| --- | --- |
| <kbd>⌘</kbd> <kbd>L</kbd> nebo <kbd>⌃</kbd> <kbd>L</kbd> | psát do řádku předního okna Finderu (když je aktivní Finder) |
| Kliknout na název složky | přejít do té složky |
| Kliknout na **›** za složkou | vybrat některou z jejích podsložek |
| Pravým tlačítkem na název složky | otevřít ji v novém okně, v terminálu nebo ve VS Code, zkopírovat cestu |
| <kbd>⌘</kbd>-klik na název složky | otevřít ji v novém okně |
| Přetáhnout soubory na název složky | přesunout je tam; s <kbd>⌥</kbd> zkopírovat, s <kbd>⌘</kbd> přesunout i na jiný disk |
| Kliknout do prázdného místa v řádku | napsat cestu; celá cesta se označí |
| Napsat `cmd`, `terminal` nebo `code` | otevřít složku v terminálu nebo ve VS Code |
| <kbd>Enter</kbd> | přejít do složky, otevřít soubor nebo webovou adresu |
| <kbd>Tab</kbd> | doplnit název složky |
| <kbd>↓</kbd> <kbd>↑</kbd> | procházet návrhy |
| <kbd>Esc</kbd> | zavřít návrhy; podruhé ukončit psaní |

Pomocí ikony v řádku nabídek můžete změnit umístění, doladit posun, zapnout spouštění po přihlášení nebo aplikaci ukončit.

## Požadavky

macOS 13 nebo novější, Apple silicon i Intel. Rozložení oken Finderu se mezi verzemi macOS liší. Nastavení polohy popisuje [Doladění](#doladění).

## První spuštění

1. Zvolte, zda vyhradit řádek a spouštět aplikaci po přihlášení, a klikněte na **Pokračovat**:
   - **Vyhradit ve Finderu řádek**: Finder pak pod panelem nástrojů drží prázdný řádek (řádek panelů) a adresní řádek leží přesně na něm, takže nic nezakrývá. Nová okna Finderu ho dostanou automaticky; v oknech, která už jsou otevřená, jednou zvolte **Zobrazení → Zobrazit řádek panelů**.
   - **Spouštět po přihlášení**: jinak řádek po restartu zmizí, dokud aplikaci znovu neotevřete.
2. macOS se zeptá, jestli smí Finder Address Bar (Fork) **ovládat Finder**. Povolte to, aby aplikace mohla zjistit a změnit složku zobrazenou v okně Finderu.
3. V řádku nabídek se objeví ikona složky. Všechno ostatní je v její nabídce.

> [!NOTE]
> Bez vyhrazeného řádku adresní řádek funguje taky, jen v zobrazení seznamu leží přes záhlaví sloupců a v ostatních zobrazeních přes horní část první položky.

## Další informace

<details>
<summary><b>Jak to funguje</b></summary>
<br>

Finder nejde rozšířit o skutečný řádek v panelu nástrojů, takže jde o malou aplikaci na pozadí, která si řádek kreslí sama:

1. Přes AppleScript se Finderu ptá, která okna jsou otevřená a jakou složku zobrazují.
2. Polohu oken čte z window serveru.
3. Přes každé okno Finderu položí panel bez rámečku a drží ho nad tím oknem, takže vypadá jako součást okna.
4. Po stisku Enteru řekne Finderu, aby dané okno přepnul na novou složku. Soubory a webové adresy předá aplikaci, která je otevře.

</details>

<details id="doladění">
<summary><b>Doladění</b></summary>
<br>

Volby **Posunout o bod výš** a **Posunout o bod níž** v nabídce řádek posunou, pokud nesedí.

Rozměry se dají změnit příkazem `defaults`, například:

```bash
defaults write io.github.hartmannjanhighcat.finder-address-bar toolbarHeight -float 52
```

| Klíč | Výchozí | Význam |
| --- | --- | --- |
| `toolbarHeight` | 52 | Výška panelu nástrojů Finderu |
| `titlebarHeight` | 28 | Výška záhlaví okna, když je panel nástrojů skrytý |
| `tabBarHeight` | 36 v macOS 26 a novějším, jinak 28 | Výška vyhrazená pro panely Finderu, je-li adresní řádek pod nimi |
| `barHeight` | 28 | Výška vyhrazená pro adresní řádek včetně svislých okrajů |
| `sidebarGap` | 8 | Mezera mezi bočním panelem a oblastí se soubory |
| `pathBarHeight` | 30 | Výška řádku cesty Finderu (umístění dole) |
| `statusBarHeight` | 28 | Výška stavového řádku Finderu (umístění dole) |
| `terminal` | `com.apple.Terminal` | Bundle ID terminálu pro `cmd` a *Otevřít v terminálu*, např. `com.googlecode.iterm2` |

Když se něco chová divně, příkaz `defaults write io.github.hartmannjanhighcat.finder-address-bar debug -bool true` zapne výpis toho, co aplikace dělá (viz aplikace Konzole).

</details>

<details>
<summary><b>Když něco nefunguje</b></summary>
<br>

- **Po restartu řádek zmizel.** Otevřete Finder Address Bar (Fork) ze složky Aplikace a v nabídce u její ikony v řádku nabídek zapněte **Spouštět po přihlášení**.
- **Řádek je vidět, ale neukazuje cestu.** Povolte aplikaci Finder Address Bar (Fork) ovládat Finder v **Nastavení systému → Soukromí a zabezpečení → Automatizace**.

</details>

<details>
<summary><b>Omezení</b></summary>
<br>

- Je to překryv, takže se při tažení nebo změně velikosti okna o zlomek vteřiny opožďuje.
- Při volbě **Pod panelem nástrojů** zůstává řádek nahoře i u okna s více panely. Využije volné místo nad oknem nebo se u okraje obrazovky zobrazí hned pod panely Finderu. Panely i tlačítko **+** zůstanou dostupné. Řádek uvnitř okna může překrýt záhlaví sloupců nebo první položku.
- V okně s jedním panelem adresní řádek ve vyhrazeném místě překrývá tlačítko **+**. Další panel otevřete klávesami ⌘T.
- *Otevřít v novém okně* neumí místo okna otevřít panel: Finder k tomu bez oprávnění Zpřístupnění nenabízí žádnou cestu.
- Zkoušeno na macOS 26 s výchozím panelem nástrojů Finderu. Jiné verze a styly panelu můžou potřebovat doladění popsané výše.

</details>

<details>
<summary><b>Odinstalace</b></summary>
<br>

V nabídce u ikony v řádku nabídek vypněte **Spouštět po přihlášení**, aplikaci ukončete a smažte. Pokud nechcete prázdný řádek, zvolte ve Finderu **Zobrazení → Skrýt řádek panelů**. Nastavení odstraníte takto:

```bash
defaults delete io.github.hartmannjanhighcat.finder-address-bar
```

</details>

## Mohlo by se vám hodit i toto

**[Universal Self-Control](https://github.com/Thominho/universal-self-control/blob/main/README.cs.md)** – máte jednu klávesnici a myš pro dva Macy a kurzor vám pořád utíká na ten druhý? Tahle aplikace v horní liště je udrží na Macu, který si vyberete. Umí i vypnout vestavěnou klávesnici a trackpad MacBooku.

---

<div align="center">

⭐ **Pokud vám to usnadnilo práci, budeme rádi za hvězdičku.** Jinak se nedozvíme, že to někomu k něčemu je.

[Licence MIT](LICENSE)

</div>
