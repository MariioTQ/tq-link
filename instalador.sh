#!/bin/sh
# Instala TQ Link en BELABOX. Todo va dentro de este archivo: no descarga nada.
#   sudo sh install.sh          instala o actualiza
#   sudo sh install.sh quitar   lo retira y deja BELABOX como estaba
set -eu
bin=/usr/local/bin/tq-link
unit=/etc/systemd/system/tq-link.service
mdns=/etc/avahi/services/tq-link.service

[ "$(id -u)" = 0 ] || { echo "Falta sudo. Usa: sudo sh install.sh"; exit 1; }

if [ "${1:-}" = quitar ]; then
  systemctl disable --now tq-link 2>/dev/null || true
  rm -f "$bin" "$unit" "$mdns"
  rm -rf /var/lib/private/tq-link /var/lib/tq-link
  systemctl daemon-reload
  echo "TQ Link se quitó."
  exit 0
fi
[ $# = 0 ] || { echo "Opción desconocida: $1"; exit 1; }

# Se revisa todo antes de tocar algo.
python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' || { echo "Falta Python 3.8 o posterior."; exit 1; }
for x in /usr/bin/ip /usr/sbin/avahi-daemon; do
  [ -x "$x" ] || { echo "Falta $x. ¿Es una BELABOX?"; exit 1; }
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/bin" <<'FIN_DEL_PROGRAMA'
@@PROGRAMA@@FIN_DEL_PROGRAMA
cat > "$tmp/unit" <<'FIN_DEL_SERVICIO'
@@SERVICIO@@FIN_DEL_SERVICIO
cat > "$tmp/mdns" <<'FIN_DEL_ANUNCIO'
@@ANUNCIO@@FIN_DEL_ANUNCIO
python3 -I -B "$tmp/bin" --version > /dev/null

install -m 755 "$tmp/bin" "$bin"
install -m 644 "$tmp/unit" "$unit"
install -D -m 644 "$tmp/mdns" "$mdns"
systemctl daemon-reload
systemctl enable tq-link 2>/dev/null
systemctl restart tq-link
sleep 4
if systemctl is-active --quiet tq-link; then
  echo "TQ Link $("$bin" --version) está listo."
  n=0
  until python3 -c 'import socket; socket.create_connection(("127.0.0.1", 1937), 2)' 2>/dev/null || [ $n = 8 ]; do n=$((n + 1)); sleep 1; done
  if [ $n = 8 ]; then
    echo "OJO: no abrió la entrada de varias cámaras. Esto dice:"
    journalctl -u tq-link -n 15 --no-pager -o cat
  else
    echo "Ya recibe varias cámaras a la vez."
  fi
  echo "En los próximos 10 minutos abre TQ Link en tu teléfono y toca Buscar mi BELABOX."
else
  echo "TQ Link no arrancó. Esto dice:"
  journalctl -u tq-link -n 15 --no-pager -o cat
  exit 1
fi
