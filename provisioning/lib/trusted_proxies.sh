# trusted_proxies.sh — Adressen des eigenen Reverse Proxys pruefen und normalisieren (Weg proxy, die nicht beworbene
# Hintertuer: REACH_MODE=proxy + DOMAIN + TRUSTED_PROXIES nur ueber die Antwort-Datei). Gesourct von provision.sh; der
# Verbund nutzt TRUSTED_PROXIES nur fuer den /etc/hosts-Pin der Knopf-Probe (common.sh hitl_chat_reachable).
# Test: tests/mock_runtime/cases.sh (TP.*).

# _ipv4_ok <a.b.c.d> — vier Oktette 0..255 ohne fuehrende Null (010 waere je nach Parser oktal = mehrdeutig).
_ipv4_ok() {
  printf '%s' "$1" | grep -qE '^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$' || return 1
  local o
  for o in ${1//./ }; do [ "$o" -le 255 ] || return 1; done
  return 0
}

# _proxy_entry_ok <ip|ip/len> — IPv4 oder IPv4-CIDR /16../32. Breitere Netze (bis hin zu 0.0.0.0/1 = halbes
# Internet) nie — ein Proxy ist ein Rechner, kein Weltausschnitt. IPv6 bewusst nicht: Heimnetz-Proxys sprechen IPv4.
_proxy_entry_ok() {
  local e="$1" ip len
  ip="${e%%/*}"
  _ipv4_ok "$ip" || return 1
  if [ "$ip" != "$e" ]; then
    len="${e#*/}"
    printf '%s' "$len" | grep -qE '^[1-9][0-9]?$' || return 1
    [ "$len" -ge 16 ] && [ "$len" -le 32 ] || return 1
  fi
  return 0
}

# _ip2int <a.b.c.d> -> 32-bit-Zahl;  _cidr_range <ip[/len]> -> "<start> <ende>" (Netzanfang..Netzende).
_ip2int() { local a b c d; IFS=. read -r a b c d <<<"$1"; printf '%s' "$(( (a << 24) | (b << 16) | (c << 8) | d ))"; }
_int2ip() { printf "%d.%d.%d.%d" $(( ($1 >> 24) & 255 )) $(( ($1 >> 16) & 255 )) $(( ($1 >> 8) & 255 )) $(( $1 & 255 )); }
_cidr_range() {
  local ip="${1%%/*}" len=32 n mask
  [ "$ip" != "$1" ] && len="${1#*/}"
  n="$(_ip2int "$ip")"
  mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
  printf '%s %s' "$(( n & mask ))" "$(( (n & mask) | (~mask & 0xFFFFFFFF) ))"
}

# normalize_trusted_proxies <roh> -> normalisierte Komma-Liste auf stdout (Leer/Komma/Leerzeichen-getrennt,
# /32 entfernt, dedupliziert, Eintraege, die in einem anderen Eintrag enthalten sind, fallen weg; Reihenfolge
# erhalten). Ungueltig -> Meldung auf stderr + rc 1.
normalize_trusted_proxies() {
  local raw="${1:-}" e f out="" list="" s1 e1 s2 e2 keep
  for e in ${raw//,/ }; do
    [ -n "$e" ] || continue
    if ! _proxy_entry_ok "$e"; then
      printf 'Ungültige Proxy-Adresse: %s (erwartet IPv4 wie 192.168.178.10 oder ein Netz ab /16 wie 192.168.178.0/24)\n' "$e" >&2
      return 1
    fi
    e="${e%/32}"
    if [ "${e%%/*}" != "$e" ]; then   # Netz auf seine Grundform (Netzadresse) bringen: 192.168.1.7/24 -> 192.168.1.0/24
      read -r s1 e1 <<<"$(_cidr_range "$e")"
      e="$(_int2ip "$s1")/${e#*/}"
    fi
    list="${list} $e"
  done
  for e in $list; do
    read -r s1 e1 <<<"$(_cidr_range "$e")"
    keep=1
    for f in $list; do
      [ "$f" = "$e" ] && continue
      read -r s2 e2 <<<"$(_cidr_range "$f")"
      # in f enthalten (bei Gleichheit des Bereichs gewinnt der fruehere Eintrag -> Duplikate fallen weg)
      if [ "$s2" -le "$s1" ] && [ "$e1" -le "$e2" ]; then
        if [ "$s1" -ne "$s2" ] || [ "$e1" -ne "$e2" ]; then keep=0; break; fi
      fi
    done
    case ",$out," in *",$e,"*) keep=0 ;; esac
    [ "$keep" -eq 1 ] && out="${out:+$out,}$e"
  done
  printf '%s' "${out:-127.0.0.1}"
}
