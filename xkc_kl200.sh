#!/usr/bin/env bash
#
# xkc_kl200.sh - Linux-Tool für den Laser-Abstandssensor XKC-KL200-2M-UART
#
# Protokoll laut Herstellerhandbuch (Shenzhen XingKeChuang, V10, 28.03.2023):
#   9-Byte-Rahmen: HDR CMD LEN ADR_H ADR_L DATA_H DATA_L ANSWER XOR8
#   - HDR/CMD   : ASCII-Befehlscode, z.B. 'b3' = 0x62 0x33
#   - LEN       : Gesamtlänge inkl. Prüfsumme (0x09, Konfiguration lesen: 0x1D)
#   - ADR       : Geräteadresse, 0xFFFF = Broadcast
#   - ANSWER    : 0x00 im Befehl, 0x66 in der Bestätigung
#   - XOR8      : XOR über alle vorherigen Bytes
#
# Lizenz: GPL-3.0 (siehe LICENSE)

export LC_ALL=C   # Byte-genaues Lesen, unabhängig von der Locale

# ---------------------------------------------------------------------------
# Exit-Codes
# ---------------------------------------------------------------------------
readonly E_OK=0
readonly E_PARAM=1
readonly E_TIMEOUT=2
readonly E_CHECKSUM=3
readonly E_RESPONSE=4
readonly E_PORT=5

# ---------------------------------------------------------------------------
# Einstellungen (über Optionen änderbar)
# ---------------------------------------------------------------------------
PORT="/dev/ttyUSB0"
BAUD=9600
TIMEOUT="1"         # Sekunden, Dezimalwerte erlaubt
ADDRESS=65535       # 0xFFFF = Broadcast
COUNT=0             # 0 = endlos (monitor/listen)
DRY_RUN=false
VERBOSE=false

readonly -a BAUD_TABLE=(2400 4800 9600 14400 19200 38400 56000 57600 115200 128000)
readonly -a STTY_RATES=(2400 4800 9600 19200 38400 57600 115200)

FD=3                # Dateideskriptor des geöffneten Ports (Senden)
RXFD=4              # Hex-Bytes vom Leseprozess (ein Byte pro Zeile)
READER_PID=""
RX=()               # zuletzt empfangener Rahmen (Hex-Bytes, Großbuchstaben)
BYTE=""             # zuletzt gelesenes Byte (Hex)

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------
err()  { echo "Fehler: $*" >&2; }
info() { echo "$*" >&2; }
dbg()  { $VERBOSE && echo "$*" >&2; return 0; }

show_usage() {
    cat <<EOF
XKC-KL200-2M-UART Laser-Abstandssensor - Linux-Tool

Verwendung: ${0##*/} [OPTIONEN] BEFEHL [PARAMETER]

OPTIONEN:
  -p, --port PORT        Serieller Port (Standard: $PORT)
  -b, --baudrate RATE    Baudrate des PCs (Standard: $BAUD)
  -t, --timeout SEK      Antwort-Timeout in Sekunden, z.B. 0.5 (Standard: $TIMEOUT)
  -a, --address ADR      Zieladresse 0-65535, dezimal oder 0x.. (Standard: 65535 = Broadcast)
  -n, --count N          Anzahl Messungen bei monitor/listen (Standard: endlos)
  -v, --verbose          Gesendete/empfangene Rahmen als Hex anzeigen
  -d, --dry-run          Nur Rahmen ausgeben, nichts senden (kein Sensor nötig)
  -h, --help             Diese Hilfe anzeigen

MESSEN:
  read                   Distanz einmalig abfragen (Ausgabe: Wert in mm)
  monitor [SEK]          Distanz zyklisch abfragen, Abstand SEK (Standard: 0.5)
  listen                 Automatisch gesendete Messwerte empfangen
  auto [INTERVALL]       Auto-Upload einschalten (opt. Intervall 1-100) und empfangen
  manual                 Auto-Upload ausschalten (manuelle Abfrage)

KONFIGURATION:
  config                 Konfiguration lesen und dekodiert anzeigen
  config-text            Konfiguration als Text lesen (Befehl 'd1')
  set-interval 1-100     Upload-Intervall in 100 ms (1 = 100 ms, 100 = 10 s)
  set-led 0-3            LED: 0=an bei Erkennung, 1=aus bei Erkennung,
                              2=immer aus, 3=immer an
  set-relay 0-1          Schaltausgang: 0=ein bei Erkennung, 1=aus bei Erkennung
  set-line 0-1           Ausgang gelbe Leitung: 0=Relais/Schalter, 1=UART
  set-speed 0-2          Reaktionsverhalten: 0=hohe Präzision, 1=normal, 2=hohe Stabilität
  set-baud WERT          Sensor-Baudrate, Index 0-9 oder Rate (z.B. 115200)
  set-address 0-65534    Geräteadresse des Sensors ändern
  reset [factory|user]   Werkseinstellung (Standard) bzw. Benutzer-Standard laden

DIAGNOSE:
  send B1 B2 .. B8       Beliebigen Rahmen senden (Prüfsumme wird ergänzt)

Beispiele:
  ${0##*/} read
  ${0##*/} -p /dev/ttyACM0 -n 20 monitor 0.2
  ${0##*/} auto 5
  ${0##*/} -d set-led 1
EOF
}

is_uint() { [[ $1 =~ ^[0-9]+$ ]]; }

# Wandelt dezimale oder 0x-Hex-Angabe in eine Zahl; gibt nichts aus bei Fehler
parse_number() {
    if [[ $1 =~ ^[0-9]+$ ]]; then
        echo $((10#$1))
    elif [[ $1 =~ ^0[xX][0-9a-fA-F]+$ ]]; then
        echo $(($1))
    fi
}

# Prüft, ob $1 eine Ganzzahl im Bereich [$2,$3] ist
check_range() {
    local val=$1 min=$2 max=$3 name=$4
    if ! is_uint "$val" || (( 10#$val < min || 10#$val > max )); then
        err "$name muss zwischen $min und $max liegen (angegeben: '${val}')"
        return $E_PARAM
    fi
}

# Aktuelle Zeit in Mikrosekunden
now_us() { local t=${EPOCHREALTIME/[.,]/}; echo $((10#$t)); }

# Sekundenangabe (z.B. "1.5") in Mikrosekunden
sec_to_us() {
    local s=$1 int frac
    [[ $s =~ ^([0-9]+)([.,]([0-9]{1,6}))?$ ]] || return 1
    int=${BASH_REMATCH[1]}
    frac=${BASH_REMATCH[3]}000000
    echo $(( 10#$int * 1000000 + 10#${frac:0:6} ))
}

hex16() { printf '%02X %02X' $(( ($1 >> 8) & 0xFF )) $(( $1 & 0xFF )); }

# XOR8 über alle übergebenen Hex-Bytes
xor8() {
    local b x=0
    for b in "$@"; do x=$(( x ^ 16#$b )); done
    printf '%02X' "$x"
}

# ---------------------------------------------------------------------------
# Serielle Schnittstelle
# ---------------------------------------------------------------------------
open_port() {
    $DRY_RUN && return 0

    local tool
    for tool in stty od stdbuf; do
        command -v "$tool" >/dev/null || { err "Benötigtes Programm '$tool' fehlt (coreutils)"; exit $E_PORT; }
    done

    if [[ ! -c $PORT ]]; then
        err "Serieller Port $PORT existiert nicht"
        exit $E_PORT
    fi
    if [[ ! -r $PORT || ! -w $PORT ]]; then
        err "Keine Lese-/Schreibrechte auf $PORT (Benutzer in Gruppe 'dialout'?)"
        exit $E_PORT
    fi

    # raw: keine Zeilenpufferung, keine CR/LF-Umsetzung, keine Signale (0x03),
    # kein XON/XOFF (0x11/0x13) - alles Bytes, die im Protokoll vorkommen.
    local -a settings=("$BAUD" raw -echo -echoe -echok -echoctl -echoke
                       -ixon -ixoff -crtscts cs8 -cstopb -parenb clocal cread
                       min 1 time 0)

    # Erst über den Pfad (clocal, damit open() nicht auf DCD wartet) ...
    if ! stty -F "$PORT" "${settings[@]}" 2>/dev/null; then
        err "Port $PORT konnte nicht mit $BAUD Baud konfiguriert werden"
        exit $E_PORT
    fi
    if ! exec 3<>"$PORT"; then
        err "Port $PORT konnte nicht geöffnet werden"
        exit $E_PORT
    fi
    # ... dann nochmals auf dem offenen Deskriptor: manche Treiber setzen die
    # Einstellungen beim erneuten Öffnen zurück.
    stty "${settings[@]}" <&3 2>/dev/null

    # Empfang über einen od-Hilfsprozess, der jedes Byte als Hex-Zeile liefert.
    # Bashs eigenes 'read' ist für den Port ungeeignet: es verstellt beim Lesen
    # von einem Terminal kurzzeitig dessen Einstellungen (z.B. CR->LF).
    exec 4< <(exec stdbuf -o0 od -An -v -tx1 -w1 <&3)
    READER_PID=$!
    dbg "Port $PORT geöffnet ($BAUD 8N1)"
}

close_port() {
    $DRY_RUN && return 0
    [[ -n $READER_PID ]] && kill "$READER_PID" 2>/dev/null
    READER_PID=""
    exec 4<&- 3>&- 2>/dev/null
}

# Liest ein Byte nach BYTE (Hex). $1 = Deadline in µs. Rückgabe 1 bei Timeout.
read_byte() {
    local deadline=$1 rest line
    rest=$(( deadline - $(now_us) ))
    (( rest > 0 )) || return 1
    read -r -t "$(printf '%d.%06d' $((rest / 1000000)) $((rest % 1000000)))" -u $RXFD line || return 1
    line=${line// /}
    [[ $line =~ ^[0-9a-fA-F]{2}$ ]] || return 1
    BYTE=${line^^}
    return 0
}

# Verwirft alles, was noch im Empfangspuffer liegt
flush_input() {
    $DRY_RUN && return 0
    local _
    while read -r -t 0.05 -u $RXFD _; do :; done
}

# Sendet einen Rahmen: Hex-Bytes ohne Prüfsumme als Parameter
send_frame() {
    local -a frame=("$@")
    frame+=("$(xor8 "${frame[@]}")")
    if $DRY_RUN; then
        echo "TX: ${frame[*]}"
        return 0
    fi
    dbg "TX: ${frame[*]}"
    local fmt
    printf -v fmt '\\x%s' "${frame[@]}"
    # shellcheck disable=SC2059  # Format besteht nur aus \xNN-Sequenzen
    printf "$fmt" >&$FD
}

# Empfängt einen Rahmen mit Kopf 0x62 und Befehl $1 (leer = beliebig) nach RX.
# $2 = Timeout in µs (optional). Synchronisiert sich am Kopfbyte neu.
recv_frame() {
    local want=$1 timeout_us=${2:-$TIMEOUT_US}
    local deadline=$(( $(now_us) + timeout_us ))
    local state=0 len=0
    RX=()

    while read_byte "$deadline"; do
        case $state in
            0)  # Kopfbyte suchen
                [[ $BYTE == 62 ]] && { RX=(62); state=1; } ;;
            1)  # Befehlsbyte
                if [[ -z $want || $BYTE == "$want" ]]; then
                    RX+=("$BYTE"); state=2
                elif [[ $BYTE == 62 ]]; then
                    RX=(62)
                else
                    RX=(); state=0
                fi ;;
            2)  # Längenbyte
                len=$((16#$BYTE))
                if (( len < 9 || len > 64 )); then
                    dbg "RX: ungültige Länge $len, neu synchronisieren"
                    RX=(); state=0
                    [[ $BYTE == 62 ]] && { RX=(62); state=1; }
                else
                    RX+=("$BYTE"); state=3
                fi ;;
            3)  RX+=("$BYTE")
                if (( ${#RX[@]} == len )); then
                    dbg "RX: ${RX[*]}"
                    local calc
                    calc=$(xor8 "${RX[@]:0:len-1}")
                    if [[ $calc != "${RX[len-1]}" ]]; then
                        dbg "RX: Prüfsumme falsch (erwartet $calc)"
                        return $E_CHECKSUM
                    fi
                    return $E_OK
                fi ;;
        esac
    done
    (( ${#RX[@]} )) && dbg "RX (unvollständig): ${RX[*]}"
    return $E_TIMEOUT
}

# Sammelt Bytes bis $1 µs lang nichts mehr kommt (bzw. Gesamt-Timeout); nach RX
recv_until_idle() {
    local idle_us=${1:-300000}
    local end=$(( $(now_us) + TIMEOUT_US ))
    RX=()
    while :; do
        local d=$(( $(now_us) + idle_us ))
        (( d > end )) && d=$end
        read_byte "$d" || break
        RX+=("$BYTE")
    done
    dbg "RX: ${RX[*]}"
}

error_text() {
    case $1 in
        "$E_TIMEOUT")  echo "keine Antwort (Timeout)" ;;
        "$E_CHECKSUM") echo "Prüfsummenfehler" ;;
        "$E_RESPONSE") echo "unerwartete Antwort" ;;
        *)             echo "Fehler $1" ;;
    esac
}

# ---------------------------------------------------------------------------
# Protokoll
# ---------------------------------------------------------------------------

# Setzt einen Parameter und wartet auf die Bestätigung 0x66.
# $1 Kopfbyte, $2 Befehlsbyte, $3 16-Bit-Wert, $4 Answer-Byte (Standard 00)
set_param() {
    local hdr=$1 cmd=$2 value=$3 ans=${4:-00} rc
    flush_input
    # shellcheck disable=SC2046
    send_frame "$hdr" "$cmd" 09 $(hex16 "$ADDRESS") $(hex16 "$value") "$ans"
    $DRY_RUN && return $E_OK

    recv_frame "$cmd"; rc=$?
    (( rc == E_OK )) || return $rc
    [[ ${RX[7]} == 66 ]] || return $E_RESPONSE
    return $E_OK
}

# Wrapper mit Meldung
apply_setting() {
    local text=$1 rc
    shift
    set_param "$@"; rc=$?
    if (( rc == E_OK )); then
        $DRY_RUN || info "OK: $text"
    else
        err "$text fehlgeschlagen: $(error_text $rc)"
    fi
    return $rc
}

# Fragt die Distanz einmal ab; Ergebnis in DISTANCE
read_distance() {
    local rc
    flush_input
    # shellcheck disable=SC2046
    send_frame 62 33 09 $(hex16 "$ADDRESS") 00 00 00
    $DRY_RUN && return $E_OK

    recv_frame 33; rc=$?
    (( rc == E_OK )) || return $rc
    DISTANCE=$(( 16#${RX[5]} * 256 + 16#${RX[6]} ))
    return $E_OK
}

timestamp() {
    local t=$EPOCHREALTIME us
    us=${t#*[.,]}
    printf '%(%H:%M:%S)T.%s' "${t%[.,]*}" "${us:0:3}"
}

format_distance() {
    local d=$1 note=""
    (( d < 10 || d > 2000 )) && note="  (außerhalb Messbereich 10-2000 mm)"
    echo "$(timestamp)  ${d} mm${note}"
}

# ---------------------------------------------------------------------------
# Befehle
# ---------------------------------------------------------------------------
cmd_read() {
    local rc
    read_distance; rc=$?
    $DRY_RUN && return $E_OK
    if (( rc == E_OK )); then
        echo "$DISTANCE"
    else
        err "Messung fehlgeschlagen: $(error_text $rc)"
    fi
    return $rc
}

cmd_monitor() {
    local interval=${1:-0.5} n=0 rc
    sec_to_us "$interval" >/dev/null || { err "Ungültiges Intervall '$interval'"; return $E_PARAM; }
    $DRY_RUN && { read_distance; return $E_OK; }

    info "Zyklische Abfrage alle ${interval}s (Strg+C beendet)"
    while (( COUNT == 0 || n < COUNT )); do
        read_distance; rc=$?
        if (( rc == E_OK )); then
            format_distance "$DISTANCE"
        else
            echo "$(timestamp)  Fehler: $(error_text $rc)"
        fi
        (( n++ ))
        (( COUNT == 0 || n < COUNT )) && sleep "$interval"
    done
}

cmd_listen() {
    local n=0 rc
    $DRY_RUN && { info "listen: nichts zu senden"; return $E_OK; }

    info "Warte auf automatisch gesendete Messwerte (Strg+C beendet)"
    flush_input
    while (( COUNT == 0 || n < COUNT )); do
        recv_frame 33 $(( 3600 * 1000000 )); rc=$?
        case $rc in
            "$E_OK")
                format_distance $(( 16#${RX[5]} * 256 + 16#${RX[6]} ))
                (( n++ )) ;;
            "$E_CHECKSUM")
                echo "$(timestamp)  Prüfsummenfehler: ${RX[*]}" ;;
        esac
    done
}

cmd_auto() {
    local interval=$1 rc
    if [[ -n $interval ]]; then
        check_range "$interval" 1 100 "Intervall" || return $E_PARAM
    fi
    apply_setting "Auto-Upload eingeschaltet" 62 34 1 || return
    if [[ -n $interval ]]; then
        apply_setting "Upload-Intervall $((10#$interval * 100)) ms" 62 35 "$((10#$interval))" || return
    fi
    cmd_listen
}

cmd_config() {
    local rc
    flush_input
    # shellcheck disable=SC2046
    send_frame 62 31 09 $(hex16 "$ADDRESS") 00 00 00
    $DRY_RUN && return $E_OK

    recv_frame 31; rc=$?
    if (( rc != E_OK )); then
        err "Konfiguration lesen fehlgeschlagen: $(error_text $rc)"
        return $rc
    fi
    if (( ${#RX[@]} < 29 )); then
        err "Konfiguration zu kurz (${#RX[@]} Bytes): ${RX[*]}"
        return $E_RESPONSE
    fi

    local -a r=("${RX[@]}")
    local baud_idx=$((16#${r[11]})) baud="?"
    (( baud_idx < ${#BAUD_TABLE[@]} )) && baud=${BAUD_TABLE[baud_idx]}

    local -a led_txt=("an bei Erkennung" "aus bei Erkennung" "immer aus" "immer an")
    local -a relay_txt=("ein bei Erkennung" "aus bei Erkennung")
    local -a line_txt=("Relais/Schalter" "UART")
    local led=$((16#${r[20]})) relay=$((16#${r[21]})) line=$((16#${r[22]}))
    local upmode=$((16#${r[16]})) upint=$((16#${r[17]}))

    echo "Rohdaten:            ${r[*]}"
    echo "Kalibrier-Flag:      0x${r[10]}"
    echo "Baudrate:            $baud_idx ($baud Baud)"
    echo "Geräteadresse:       $(( 16#${r[12]} * 256 + 16#${r[13]} ))"
    echo "Schaltabstand:       $(( 16#${r[14]} * 256 + 16#${r[15]} )) mm"
    echo "Upload-Modus:        $upmode (laut Befehlstabelle 0=manuell, 1=automatisch;"
    echo "                         das Datenblatt ist hier widersprüchlich)"
    echo "Upload-Intervall:    $upint ($(( upint * 100 )) ms)"
    echo "LED-Modus:           $led (${led_txt[led]:-?})"
    echo "Relais-Modus:        $relay (${relay_txt[relay]:-?})"
    echo "Ausgang gelbe Ltg.:  $line (${line_txt[line]:-?})"
}

cmd_config_text() {
    flush_input
    # shellcheck disable=SC2046
    send_frame 64 31 09 $(hex16 "$ADDRESS") 00 00 00
    $DRY_RUN && return $E_OK

    recv_until_idle 300000
    if (( ${#RX[@]} == 0 )); then
        err "Keine Antwort"
        return $E_TIMEOUT
    fi
    local b out=""
    for b in "${RX[@]}"; do
        local v=$((16#$b))
        if (( v == 10 || v == 13 || (v >= 32 && v < 127) )); then
            printf -v out '%s%b' "$out" "\\x$b"
        else
            out+="<$b>"
        fi
    done
    echo "$out"
}

cmd_set_baud() {
    local arg=$1 idx="" i
    if ! is_uint "$arg"; then
        err "Baudrate fehlt oder ungültig"
        return $E_PARAM
    fi
    if (( 10#$arg <= 9 )); then
        idx=$((10#$arg))
    else
        for i in "${!BAUD_TABLE[@]}"; do
            (( BAUD_TABLE[i] == 10#$arg )) && idx=$i
        done
    fi
    if [[ -z $idx ]]; then
        err "Baudrate '$arg' nicht unterstützt (${BAUD_TABLE[*]})"
        return $E_PARAM
    fi
    local rate=${BAUD_TABLE[idx]}
    apply_setting "Sensor-Baudrate $rate (Index $idx)" 62 30 "$idx" || return
    $DRY_RUN && return $E_OK
    info "Hinweis: künftig mit '-b $rate' aufrufen."
    if [[ " ${STTY_RATES[*]} " != *" $rate "* ]]; then
        info "Warnung: $rate ist keine Standard-Baudrate unter Linux; stty kann sie evtl. nicht einstellen."
    fi
}

cmd_set_address() {
    local new
    new=$(parse_number "$1")
    if [[ -z $new ]] || (( new > 65534 )); then
        err "Adresse muss zwischen 0 und 65534 liegen"
        return $E_PARAM
    fi
    apply_setting "Geräteadresse $new" 62 32 "$new" || return
    $DRY_RUN || info "Hinweis: Einzelansprache künftig mit '-a $new' (Broadcast 65535 geht weiterhin)."
}

cmd_reset() {
    case ${1:-factory} in
        factory) apply_setting "Werkseinstellungen geladen" 62 39 65535 FE ;;
        user)    apply_setting "Benutzer-Standard geladen"  62 39 65535 FD ;;
        *)       err "reset erwartet 'factory' oder 'user'"; return $E_PARAM ;;
    esac
}

cmd_send() {
    local -a bytes=() b
    if (( $# != 8 )); then
        err "send erwartet genau 8 Hex-Bytes (Prüfsumme wird ergänzt)"
        return $E_PARAM
    fi
    for b in "$@"; do
        b=${b#0x}; b=${b#0X}
        [[ $b =~ ^[0-9a-fA-F]{1,2}$ ]] || { err "Ungültiges Byte '$b'"; return $E_PARAM; }
        bytes+=("$(printf '%02X' "$((16#$b))")")
    done
    flush_input
    send_frame "${bytes[@]}"
    $DRY_RUN && return $E_OK
    recv_until_idle 300000
    if (( ${#RX[@]} == 0 )); then
        err "Keine Antwort"
        return $E_TIMEOUT
    fi
    echo "RX: ${RX[*]}"
}

# ---------------------------------------------------------------------------
# Hauptprogramm
# ---------------------------------------------------------------------------
need_arg() {
    if [[ -z $2 ]]; then
        err "Befehl '$1' benötigt einen Parameter"
        exit $E_PARAM
    fi
}

main() {
    local cmd="" a
    local -a args=()

    while (( $# )); do
        case $1 in
            -p|--port)     PORT=$2; shift 2 ;;
            -b|--baudrate) BAUD=$2; shift 2 ;;
            -t|--timeout)  TIMEOUT=$2; shift 2 ;;
            -a|--address)  ADDRESS=$2; shift 2 ;;
            -n|--count)    COUNT=$2; shift 2 ;;
            -v|--verbose)  VERBOSE=true; shift ;;
            -d|--dry-run)  DRY_RUN=true; shift ;;
            -h|--help)     show_usage; exit $E_OK ;;
            -*)
                # negative Zahlen sind keine Optionen, aber auch keine gültigen Werte
                err "Unbekannte Option '$1'"; show_usage >&2; exit $E_PARAM ;;
            *)
                if [[ -z $cmd ]]; then cmd=$1; else args+=("$1"); fi
                shift ;;
        esac
    done

    if [[ -z $cmd ]]; then
        err "Kein Befehl angegeben"
        show_usage >&2
        exit $E_PARAM
    fi

    # Optionen prüfen
    if [[ " ${BAUD_TABLE[*]} " != *" $BAUD "* ]]; then
        err "Baudrate '$BAUD' nicht unterstützt (${BAUD_TABLE[*]})"
        exit $E_PARAM
    fi
    TIMEOUT_US=$(sec_to_us "$TIMEOUT") || { err "Ungültiger Timeout '$TIMEOUT'"; exit $E_PARAM; }
    (( TIMEOUT_US > 0 )) || { err "Timeout muss größer 0 sein"; exit $E_PARAM; }
    a=$(parse_number "$ADDRESS")
    if [[ -z $a ]] || (( a > 65535 )); then
        err "Adresse muss zwischen 0 und 65535 liegen"
        exit $E_PARAM
    fi
    ADDRESS=$a
    is_uint "$COUNT" || { err "Anzahl muss eine Zahl sein"; exit $E_PARAM; }
    COUNT=$((10#$COUNT))

    if [[ -z ${EPOCHREALTIME:-} ]]; then
        err "Bash 5.0 oder neuer erforderlich"
        exit $E_PARAM
    fi

    # Parameter vor dem Öffnen des Ports prüfen
    case $cmd in
        set-interval) need_arg "$cmd" "${args[0]}"; check_range "${args[0]}" 1 100 "Intervall"    || exit $E_PARAM ;;
        set-led)      need_arg "$cmd" "${args[0]}"; check_range "${args[0]}" 0 3   "LED-Modus"    || exit $E_PARAM ;;
        set-relay)    need_arg "$cmd" "${args[0]}"; check_range "${args[0]}" 0 1   "Relais-Modus" || exit $E_PARAM ;;
        set-line|set-comm-mode)
                      need_arg "$cmd" "${args[0]}"; check_range "${args[0]}" 0 1   "Ausgangsmodus" || exit $E_PARAM ;;
        set-speed)    need_arg "$cmd" "${args[0]}"; check_range "${args[0]}" 0 2   "Reaktionsmodus" || exit $E_PARAM ;;
        set-baud|set-address) need_arg "$cmd" "${args[0]}" ;;
        read|monitor|listen|auto|manual|config|config-text|reset|send) ;;
        *)  err "Unbekannter Befehl '$cmd'"; show_usage >&2; exit $E_PARAM ;;
    esac

    # Leseprozess auch bei Abbruch beenden, sonst liest er weiter vom Port
    trap 'close_port' EXIT
    trap 'close_port; echo >&2; exit 130' INT
    trap 'close_port; exit 143' TERM HUP
    trap 'close_port; exit 141' PIPE
    open_port

    local rc=$E_OK v=0
    is_uint "${args[0]}" && v=$((10#${args[0]}))
    case $cmd in
        read)          cmd_read; rc=$? ;;
        monitor)       cmd_monitor "${args[0]}"; rc=$? ;;
        listen)        cmd_listen; rc=$? ;;
        auto)          cmd_auto "${args[0]}"; rc=$? ;;
        manual)        apply_setting "Manueller Abfragemodus" 62 34 0; rc=$? ;;
        config)        cmd_config; rc=$? ;;
        config-text)   cmd_config_text; rc=$? ;;
        set-interval)  apply_setting "Upload-Intervall $((v * 100)) ms" 62 35 "$v"; rc=$? ;;
        set-led)       apply_setting "LED-Modus $v"         62 37 "$v"; rc=$? ;;
        set-relay)     apply_setting "Relais-Modus $v"      62 38 "$v"; rc=$? ;;
        set-line|set-comm-mode)
                       apply_setting "Ausgangsmodus $v ($( ((v)) && echo UART || echo Relais ))" 61 30 "$v"; rc=$? ;;
        set-speed)     apply_setting "Reaktionsmodus $v"    61 32 "$v"; rc=$? ;;
        set-baud)      cmd_set_baud "${args[0]}"; rc=$? ;;
        set-address)   cmd_set_address "${args[0]}"; rc=$? ;;
        reset)         cmd_reset "${args[0]}"; rc=$? ;;
        send)          cmd_send "${args[@]}"; rc=$? ;;
    esac

    close_port
    exit $rc
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
