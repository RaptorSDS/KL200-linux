# XKC-KL200 Laser-Abstandssensor – Linux-Tool

Bash-Skript zum Auslesen und Konfigurieren des Laser-Abstandssensors
**XKC-KL200-2M-UART** (Shenzhen XingKeChuang) über eine serielle Schnittstelle unter Linux.

## Funktionen

- Einmalige und zyklische Distanzmessung (manueller Abfragemodus)
- Empfang automatisch gesendeter Messwerte (Auto-Upload)
- Konfiguration lesen (dekodiert oder als Text)
- Alle per UART einstellbaren Parameter: LED-, Relais-, Ausgangs- und Reaktionsmodus,
  Upload-Intervall, Baudrate, Geräteadresse
- Werkseinstellung bzw. Benutzer-Standard laden
- Ansprache einzelner Sensoren über ihre Adresse (Standard: Broadcast)
- `--dry-run` zeigt die Hex-Rahmen an, ohne einen Sensor zu benötigen
- `send` für beliebige Rahmen (Prüfsumme wird automatisch ergänzt)

Der Schaltabstand („Kalibrierung“) lässt sich laut Datenblatt nicht per UART einstellen,
sondern nur über die Taste am Sensor (siehe [Schaltabstand einlernen](#schaltabstand-einlernen)).
Der aktuell eingestellte Wert wird von `config` angezeigt.

## Voraussetzungen

- Linux, **Bash ab Version 5.0**
- coreutils: `stty`, `od`, `stdbuf` (auf praktisch allen Distributionen vorhanden)
- USB-UART-Adapter (3,3 V oder 5 V) und Netzteil 5–24 V für den Sensor
- Zugriff auf den seriellen Port (Gruppe `dialout`)

## Verdrahtung

| Ader    | Sensor-Funktion            | Anschluss                                   |
|---------|----------------------------|---------------------------------------------|
| braun   | VCC 5–24 V DC              | Netzteil +                                  |
| blau    | GND                        | Netzteil − **und** GND des USB-UART-Adapters |
| gelb    | TX (Signalausgang)         | RX des Adapters                             |
| schwarz | RX (Signaleingang)         | TX des Adapters                             |

**Wichtig:** Der gelbe Ausgang ist laut Schaltbild ein **Open-Collector (NPN-Transistor)**.
Er zieht die Leitung nur nach GND. Ohne **Pull-up-Widerstand von ca. 1 kΩ zwischen gelb
und der Logikspannung des Adapters (3,3 V bzw. 5 V)** kommen keine oder nur verfälschte
Daten an. Manche Adapter haben einen schwachen internen Pull-up, der bei 9600 Baud
reichen kann – bei Problemen den externen Widerstand ergänzen.

Im Relais-/Schaltermodus (`set-line 0`) arbeitet die gelbe Leitung als Schaltausgang
und sendet keine UART-Daten. Befehle werden über die schwarze Leitung trotzdem
angenommen, d. h. mit `set-line 1` lässt sich wieder auf UART umschalten.

## Installation

```bash
git clone https://github.com/RaptorSDS/KL200-linux.git
cd KL200-linux
chmod +x xkc_kl200.sh
sudo usermod -a -G dialout "$USER"   # danach neu anmelden
```

## Verwendung

```
./xkc_kl200.sh [OPTIONEN] BEFEHL [PARAMETER]
```

### Optionen

| Option                | Beschreibung                                              | Standard       |
|-----------------------|-----------------------------------------------------------|----------------|
| `-p, --port PORT`     | Serieller Port                                            | `/dev/ttyUSB0` |
| `-b, --baudrate RATE` | Baudrate des PCs (muss zur Sensor-Baudrate passen)        | `9600`         |
| `-t, --timeout SEK`   | Antwort-Timeout, Dezimalwerte erlaubt (z. B. `0.5`)       | `1`            |
| `-a, --address ADR`   | Zieladresse 0–65535, dezimal oder `0x…`                   | `65535` (Broadcast) |
| `-n, --count N`       | Anzahl Messungen bei `monitor`/`listen`                   | endlos         |
| `-v, --verbose`       | Gesendete und empfangene Rahmen als Hex anzeigen          | –              |
| `-d, --dry-run`       | Nur Rahmen ausgeben, nichts senden                        | –              |
| `-h, --help`          | Hilfe anzeigen                                            | –              |

### Befehle

| Befehl                  | Beschreibung                                                     |
|-------------------------|------------------------------------------------------------------|
| `read`                  | Distanz einmal abfragen, Ausgabe nur der Zahl in mm (für Skripte) |
| `monitor [SEK]`         | Distanz zyklisch abfragen (Standard alle 0,5 s)                  |
| `listen`                | Automatisch gesendete Messwerte empfangen (ohne Konfig-Änderung) |
| `auto [1-100]`          | Auto-Upload einschalten, optional Intervall setzen, dann empfangen |
| `manual`                | Auto-Upload ausschalten                                          |
| `config`                | Konfiguration lesen und dekodiert anzeigen                       |
| `config-text`           | Konfiguration als Text lesen                                     |
| `set-interval 1-100`    | Upload-Intervall in 100 ms                                       |
| `set-led 0-3`           | LED-Modus                                                        |
| `set-relay 0-1`         | Schaltlogik des Ausgangs                                         |
| `set-line 0-1`          | Funktion der gelben Leitung: 0 = Schalter, 1 = UART (`set-comm-mode` geht weiterhin) |
| `set-speed 0-2`         | Reaktionsverhalten (Filter)                                      |
| `set-baud WERT`         | Sensor-Baudrate, Index 0–9 oder Rate                             |
| `set-address 0-65534`   | Geräteadresse ändern                                             |
| `reset [factory\|user]` | Werkseinstellung (Standard) bzw. Benutzer-Standard laden         |
| `send B1 … B8`          | Beliebigen Rahmen senden, Antwort als Hex ausgeben               |

### Beispiele

```bash
# Einmal messen, Wert in einer Variablen weiterverwenden
dist=$(./xkc_kl200.sh read) && echo "Abstand: $dist mm"

# 20 Messungen im Abstand von 0,2 s
./xkc_kl200.sh -n 20 monitor 0.2

# Auto-Upload alle 500 ms und mitlesen (Strg+C beendet)
./xkc_kl200.sh auto 5

# Konfiguration anzeigen, mit Hex-Protokoll
./xkc_kl200.sh -v config

# Sensor mit Adresse 1 an anderem Port ansprechen
./xkc_kl200.sh -p /dev/ttyACM0 -a 1 read

# Nur anzeigen, welcher Rahmen gesendet würde
./xkc_kl200.sh -d set-led 1
# TX: 62 37 09 FF FF 00 01 00 5D
```

### Exit-Codes

| Code | Bedeutung                       |
|------|---------------------------------|
| 0    | Erfolg                          |
| 1    | Ungültiger Befehl oder Parameter |
| 2    | Timeout (keine Antwort)         |
| 3    | Prüfsummenfehler                |
| 4    | Unerwartete Antwort             |
| 5    | Port-Fehler (fehlt, keine Rechte, …) |

## Konfigurationsparameter

| Parameter         | Werte                                                                  | Werkseinstellung |
|-------------------|------------------------------------------------------------------------|------------------|
| LED-Modus         | 0 = an bei Erkennung, 1 = aus bei Erkennung, 2 = immer aus, 3 = immer an | 0 |
| Relais-Modus      | 0 = ein bei Erkennung, 1 = aus bei Erkennung                           | 0 |
| Ausgang (Line)    | 0 = Relais/Schalter, 1 = UART                                          | modellabhängig |
| Reaktionsmodus    | 0 = hohe Präzision, 1 = normal, 2 = hohe Stabilität                    | – |
| Upload-Modus      | 0 = manuelle Abfrage, 1 = automatisch (siehe Hinweis unten)            | – |
| Upload-Intervall  | 1–100 × 100 ms (1 = 100 ms, 10 = 1 s, 100 = 10 s)                      | 10 |
| Geräteadresse     | 0–65534, 65535 = Broadcast                                             | 0 |
| Baudrate          | 0 = 2400, 1 = 4800, 2 = 9600, 3 = 14400, 4 = 19200, 5 = 38400, 6 = 56000, 7 = 57600, 8 = 115200, 9 = 128000 | 2 (9600) |

Nach `set-baud` muss das Skript mit der neuen Rate aufgerufen werden (`-b`).
14400, 56000 und 128000 sind keine Linux-Standardraten und funktionieren je nach
Adapter nicht.

## Schaltabstand einlernen

Nur per Taste am Sensor, nicht per UART:

1. Sensor fest montieren, Objekt (z. B. Karton ca. 80 × 80 cm) im gewünschten Abstand
   (10–2000 mm) davor platzieren.
2. Taste auf der Rückseite ca. 3 s drücken – die LED blinkt langsam (1 s / 1 s).
3. Nach ca. 3 s ist der Abstand gespeichert, die LED leuchtet dauerhaft.
4. Schnelles Blinken (50 ms / 50 ms) = Abstand außerhalb des Bereichs oder Messung instabil.

## Technische Daten (Auszug Datenblatt)

| Eigenschaft        | Wert                                       |
|--------------------|--------------------------------------------|
| Messbereich        | 10–2000 mm (in der Sonne ca. 1000 mm)      |
| Genauigkeit        | ±4 %                                       |
| Wellenlänge        | 940 nm                                     |
| Öffnungswinkel     | Sender 35°, Empfänger 25°                  |
| Betriebsspannung   | 5–24 V DC, ca. 15 mA                       |
| Ausgangsstrom      | max. 300 mA, Kurzschlussabschaltung > 1 A  |
| Temperatur         | −20 … 65 °C (Lagerung bis 85 °C)           |
| Gewinde / Einbau   | M22, Einbauloch Ø 22,5 mm mit Abflachung auf 20 mm |

Mindestgröße des Objekts ≈ Abstand × 0,4666 (z. B. 467 mm bei 1 m, 934 mm bei 2 m).
Starkes Fremdlicht und Staub verkürzen bzw. verfälschen die Messung.

## Protokoll

Schnittstelle: 9600 Baud, 8 Datenbits, keine Parität, 1 Stoppbit.
Jeder Rahmen besteht aus 9 Bytes:

| Byte | Inhalt                                        |
|------|-----------------------------------------------|
| 1–2  | Befehl als ASCII, z. B. `b3` = `62 33`        |
| 3    | Länge des ganzen Rahmens (`09`, Konfiguration lesen: `1D`) |
| 4–5  | Adresse (High/Low), `FF FF` = Broadcast      |
| 6–7  | Daten (High/Low)                              |
| 8    | `00` im Befehl, `66` in der Bestätigung       |
| 9    | XOR über die Bytes 1–8                        |

| Befehl  | Bytes   | Funktion                          |
|---------|---------|-----------------------------------|
| `b0`    | `62 30` | Baudrate setzen                   |
| `b1`    | `62 31` | Konfiguration lesen (29 Bytes)    |
| `b2`    | `62 32` | Adresse setzen                    |
| `b3`    | `62 33` | Distanz lesen / Auto-Upload-Daten |
| `b4`    | `62 34` | Upload-Modus                      |
| `b5`    | `62 35` | Upload-Intervall                  |
| `b7`    | `62 37` | LED-Modus                         |
| `b8`    | `62 38` | Relais-Modus                      |
| `b9`    | `62 39` | Werkseinstellung (`FF FF FE`) / Benutzer-Standard (`FF FF FD`) |
| `a0`    | `61 30` | Ausgang Relais/UART               |
| `a2`    | `61 32` | Reaktionsmodus                    |
| `d1`    | `64 31` | Konfiguration als Text lesen      |

Antworten beginnen immer mit `62`, auch bei `61`/`64`-Befehlen.
Beispiel Distanz: `62 33 09 00 00 00 E2 00 BA` → `0x00E2` = 226 mm.

### Unstimmigkeiten im Datenblatt

- **Upload-Modus:** Die Parametertabellen nennen „0 = automatisch, 1 = manuell“, die
  Befehlstabelle „0 = manuell, 1 = automatisch“. Das Skript folgt der Befehlstabelle.
  Mit `config` lässt sich am eigenen Sensor prüfen, was tatsächlich gesetzt ist.
- **Kalibrierbereich:** 10–2000 mm bzw. 30–2000 mm, je nach Tabelle.

## Fehlerbehebung

| Problem                             | Prüfen                                                         |
|-------------------------------------|----------------------------------------------------------------|
| `keine Antwort (Timeout)`           | Pull-up an gelb? TX/RX vertauscht? Gemeinsame Masse? Baudrate (`-b`)? Ausgang auf UART (`set-line 1`)? |
| `Prüfsummenfehler`                  | Pull-up zu schwach, Leitung zu lang, falsche Baudrate          |
| `Keine Lese-/Schreibrechte`         | `groups` → enthält `dialout`? Neu anmelden                     |
| Port unbekannt                      | `ls -l /dev/ttyUSB* /dev/ttyACM*`, `dmesg \| tail`              |
| Werte springen                      | `set-speed 2` (hohe Stabilität), Objektgröße/Fremdlicht beachten |

Mit `-v` werden alle gesendeten und empfangenen Bytes angezeigt.
`send` erlaubt das Testen einzelner Rahmen, z. B. `./xkc_kl200.sh send 62 31 09 FF FF 00 00 00`.

LED-Anzeigen am Sensor:

| LED                    | Bedeutung              |
|------------------------|------------------------|
| blinkt 50 ms / 50 ms   | Kurzschluss am Ausgang bzw. Kalibrierfehler |
| Puls 10 ms / 2 s       | Defekt                 |
| blinkt 1 s / 1 s       | Kalibrierung läuft     |
| an / aus               | Objekt erkannt / nicht erkannt (bei LED-Modus 0) |

## Archiv

Die ursprüngliche Version des Skripts liegt unter [`archiv/xkc_kl200.sh`](archiv/xkc_kl200.sh).
Sie ist nicht funktionsfähig (u. a. fehlerhafte Parameterübergabe, Binärdaten in
Bash-Variablen, kein Raw-Modus) und dient nur als Referenz.

## Lizenz

GPL-3.0 – siehe [LICENSE](LICENSE).
