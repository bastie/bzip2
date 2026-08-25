# Lastenheft: `BZip2Core` – Library-Target für Swift-Projekte

Status: verabschiedet (2026-08-25)
Bezug: <doc:ADR-0011> in `Sources/BZip2Core/bzip2.docc/` (technische Umsetzung);
dieses Dokument beschreibt die Anforderungen aus Sicht des Auftraggebers.

## 1. Ausgangssituation

`bsip2` ist bislang ausschließlich als ausführbares Kommandozeilenwerkzeug
(`bzip2`, SwiftPM `.executableTarget`) aufgebaut. Die komplette
Kompressions-/Dekompressionslogik lag im selben Target wie der CLI-Code und
war dadurch für andere Swift-Projekte nicht als Bibliothek nutzbar – ein
`.executableTarget` erzeugt kein linkbares Library-Produkt.

Das Original-`bzip2` 1.0.8 (C) stellt dagegen zwei Dinge bereit: das
CLI-Tool *und* die C-Bibliothek `libbz2` mit der öffentlichen Schnittstelle
aus `bzlib.h` (`bz_stream`, `BZ2_bzCompressInit`/`BZ2_bzCompress`/
`BZ2_bzCompressEnd`, `BZ2_bzBuffToBuffCompress`/`...Decompress` usw.).

## 2. Ziel

Ein zusätzliches SwiftPM-Library-Produkt `BZip2Core`, das andere
Swift-Projekte per `import BZip2Core` einbinden können, um Daten
bit-identisch zum Referenz-`bzip2` 1.0.8 zu komprimieren und zu
dekomprimieren – inklusive der optionalen GPU-Beschleunigung des
Suffix-Sorts (siehe ADR-0007).

## 3. Muss-Anforderungen

1. Ein eigenes SwiftPM-Produkt `.library(name: "BZip2Core", …)`, das ohne
   Abhängigkeit von einem `main`/ausführbaren Ziel eingebunden werden kann.
2. Kompression und Dekompression eines vollständigen Byte-Puffers
   (`[UInt8]`/`Data`) zu einem bzw. aus einem gültigen `.bz2`-Strom.
3. Blockgrößen-Auswahl entsprechend `-1` … `-9` des Originals.
4. Die Hardware-Nutzung für die blockweise Suffix-Sortierung ist über
   einen expliziten, geschlossenen Enum-Parameter steuerbar --
   `BZip2ComputeStrategy` mit den Fällen `.singleCore` (keine Nebenläufig-
   keit), `.multiCore` (Standard; bestehender Lane-Pool über verfügbare
   CPU-Kerne) und `.manyCoreGPU` (zusätzlich GPU-Beschleunigung, siehe
   ADR-0007) -- statt eines rohen `useGPU: Bool`. Innerhalb eines
   Systems mit GPU ist der Fallback pro Block weiterhin transparent und
   bit-identisch (`.manyCoreGPU` fällt für einzelne, zu kleine oder gerade
   ausgelastete Blöcke lautlos auf die CPU zurück). Ist auf dem System
   überhaupt keine GPU vorhanden, wirft `.manyCoreGPU` stattdessen sofort
   einen Fehler (`BZip2Error.gpuUnavailable`), statt unbemerkt mit
   CPU-Geschwindigkeit weiterzulaufen -- siehe ADR-0012 für die
   vollständige Begründung dieser bewussten Design-Entscheidung.
5. Fehlerfälle (kein gültiges `.bz2`, CRC-Fehler, korrupte Blöcke,
   angeforderte aber nicht verfügbare GPU) werden über einen
   öffentlichen, swift-typischen Fehlertyp (`throws`) an den Aufrufer
   gemeldet, nicht über Rückgabecodes.
6. Das bestehende CLI-Werkzeug `bzip2` bleibt im Standardverhalten
   (`--multi-core` implizit, wie zuvor) und in der Ausgabe unverändert
   und nutzt intern dieselbe Bibliothek (keine Code-Duplizierung). Es
   erhält passend zu Punkt 4 zusätzliche, rein additive Flags
   (`--single-core`, `--multi-core` neben dem bestehenden `--gpu`).
7. Die bestehende Testsuite bleibt lauffähig und deckt weiterhin dieselbe
   Logik ab, unabhängig davon, in welchem Zieltarget sie jetzt liegt.
8. Die Architekturentscheidung wird wie der Rest des Projekts als ADR in
   `bzip2.docc` dokumentiert.
9. Für die neu hinzugekommene öffentliche Oberfläche (`BZip2Level`,
   `Data`-Überladungen, öffentlicher `BZip2Error`) existieren eigene Tests,
   nicht nur eine Anpassung bestehender Tests. Diese Tests binden
   `BZip2Core` bewusst *ohne* `@testable` ein, damit ein versehentlich
   nicht-öffentlich gebliebenes Symbol den Build dieser Testdatei bricht
   (siehe `Tests/bzip2Tests/BZip2CoreAPITests.swift`).

## 4. Explizite Abweichung von der Original-Schnittstelle

**Dies ist eine bewusste, gewollte Anforderung, keine Einschränkung:**
`BZip2Core` muss die öffentliche Swift-API **nicht** an die Original-C-API
(`bzlib.h`) anlehnen. Insbesondere:

- Keine Nachbildung des inkrementellen `bz_stream`/`BZ2_bzCompressInit`/
  `BZ2_bzCompress`/`BZ2_bzCompressEnd`-Zustandsautomaten. Dessen
  manuelles Puffer-Handling (`avail_in`/`avail_out`/`next_in`/`next_out`,
  wiederholte `BZ_RUN`/`BZ_FLUSH`/`BZ_FINISH`-Aufrufe) ist ein C-Idiom für
  Umgebungen ohne High-Level-Speicherverwaltung; in Swift ist ein
  Ganzpuffer-Ansatz (`[UInt8]`/`Data` rein/raus) das natürlichere Mittel,
  solange kein echter Streaming-Bedarf (siehe Abschnitt 6) besteht.
- Keine Nachbildung der Low-Level-Puffer-Helfer
  `BZ2_bzBuffToBuffCompress`/`BZ2_bzBuffToBuffDecompress` (C-typische
  `Int32`-Größenzeiger-Parameter statt Swift-Collections).
- Stattdessen: eine `async`/`throws`-basierte, swift-idiomatische API
  (`BZip2.compress(_:level:strategy:) async throws -> Data`,
  `BZip2.decompress(_:) throws -> Data`), ein geschlossener
  `BZip2Level`-Enum anstelle eines rohen `Int`-Parameters, und
  `Data`-Überladungen zusätzlich zu `[UInt8]`.

Begründung: Zielgruppe sind Swift-Projekte, nicht C-Interop-Szenarien. Eine
1:1-Portierung der C-Zustandsautomaten-API würde unidiomatischen,
fehleranfälligen Swift-Code erzwingen (manuelles Fortschreiben von
Zeigern/Zählern, das Swift durch `Array`/`Data`/`throws`/`async` ohnehin
sicherer und einfacher löst), ohne dass ein Bit-Kompatibilitätsvorteil
entstünde – die Bit-Kompatibilität wird ausschließlich durch das
`.bz2`-Dateiformat selbst hergestellt (siehe ADR-0001), nicht durch die
Form der Programmierschnittstelle, die es erzeugt.

## 5. Nicht-Ziele (bewusst außerhalb dieses Lastenhefts)

- Keine Objective-C-/C-Bridging-Header für Nicht-Swift-Aufrufer.
- Keine Wiederherstellung einer `bz_stream`-kompatiblen Low-Level-API (kann
  bei Bedarf als eigenständige, spätere Erweiterung ergänzt werden, ohne
  `BZip2Core`s bestehende Ganzpuffer-API zu brechen).
- Keine Anpassung der Kompressions-/Dekompressionsalgorithmen selbst – das
  bestehende, bit-für-bit-kompatible Verhalten (ADR-0001 ff.) bleibt
  unverändert; dieses Lastenheft betrifft ausschließlich das
  Bibliotheks-Produkt und dessen öffentliche Schnittstelle.

## 6. Offene Punkte / mögliche Folgearbeiten

- Ein echter Streaming-Modus (z. B. `AsyncSequence<UInt8>`-basiert) für
  Eingaben, die nicht komplett im Speicher gehalten werden sollen, ist
  nicht Teil dieses Lastenhefts. Sollte künftig Bedarf entstehen, ist er
  additiv zur bestehenden Ganzpuffer-API zu ergänzen.
- Verpackung als versioniertes, über die Swift Package Registry oder eine
  Git-Tag-Referenz konsumierbares Produkt (Versionierung, Release-Tagging)
  ist nicht Gegenstand dieses Lastenhefts.

## 7. Abnahmekriterien

1. `swift build` baut das Produkt `BZip2Core` sowie weiterhin das
   ausführbare Ziel `bzip2` auf dem Ziel-Mac (Xcode/Swift 6.3) ohne
   Fehler.
2. `swift test` läuft die vorhandene Testsuite unverändert grün durch
   (insbesondere `RoundTripTests`, `CorpusTests`, `ReferenceComparisonTests`,
   `RegressionTests`, `GPUSuffixArrayTests`, `CLIOptionsTests`).
3. Ein separates, minimales SwiftPM-Beispielprojekt kann `BZip2Core` per
   lokalem Pfad-Dependency einbinden, `BZip2.compress(_:)`/
   `BZip2.decompress(_:)` (Data- oder `[UInt8]`-Variante) aufrufen und
   erhält bit-identische Ergebnisse zum Referenz-`bzip2`. Ein erster,
   projektinterner Nachweis dafür ist bereits
   `Tests/bzip2Tests/BZip2CoreAPITests.swift` (kein `@testable import`),
   ersetzt aber nicht den Test in einem wirklich separaten Package.
4. Das CLI-Standardverhalten von `bzip2` (Flags, Exit-Codes, Ausgabedateien)
   ist gegenüber dem Stand vor dieser Änderung unverändert; `--single-core`
   und `--multi-core` sind neue, rein additive Flags (siehe Punkt 4 in
   Abschnitt 3 und ADR-0012).
5. `BZip2ComputeStrategy.manyCoreGPU` verhält sich korrekt in beiden
   Fällen: liefert auf einem System mit GPU bit-identische Ergebnisse zu
   `.multiCore`, und wirft auf einem System ganz ohne GPU
   `BZip2Error.gpuUnavailable`. Da `swift test` auf genau einer der beiden
   Umgebungen läuft, deckt `GPUSuffixArrayTests`/`BZip2CoreAPITests`
   jeweils nur den zur laufenden Maschine passenden, `.enabled(if:)`-
   gegateten Testfall ab -- beide Code-Pfade müssen dennoch fehlerfrei
   kompilieren.
