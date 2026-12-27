#!/bin/sh
# Instala TQ Link en BELABOX. Todo va dentro de este archivo: no descarga nada.
#   sudo sh install.sh          instala o actualiza
#   sudo sh install.sh regresar   vuelve a la versión que tenías antes de esta, con tus mismos ajustes
#   sudo sh install.sh quitar   lo retira y deja BELABOX como estaba
set -eu
bin=/usr/local/bin/tq-link
unit=/etc/systemd/system/tq-link.service
mdns=/etc/avahi/services/tq-link.service
inset=/etc/systemd/system/tq-recuadro.service
door=/etc/systemd/system/tq-recuadro.socket
saved=/usr/local/lib/tq-link   # la versión anterior completa, para poder regresar sin internet

[ "$(id -u)" = 0 ] || { echo "Falta sudo. Usa: sudo sh install.sh"; exit 1; }

if [ "${1:-}" = quitar ]; then
  systemctl disable --now tq-link 2>/dev/null || true
  systemctl disable --now tq-recuadro.socket 2>/dev/null || true
  systemctl stop tq-recuadro.service 2>/dev/null || true
  rm -f "$bin" "$unit" "$mdns" "$inset" "$door"
  rm -rf /var/lib/private/tq-link /var/lib/tq-link /var/cache/tq-recuadro /run/tq-recuadro "$saved"
  systemctl daemon-reload
  echo "TQ Link se quitó."
  exit 0
fi
back=
if [ "${1:-}" = regresar ]; then
  back=1
  for x in bin unit mdns inset door; do
    [ -s "$saved/$x" ] || { echo "No hay una versión anterior guardada. No se cambió nada."; exit 1; }
  done
elif [ $# != 0 ]; then
  echo "Opción desconocida: $1"
  exit 1
fi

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
cat > "$tmp/inset" <<'FIN_DEL_RECUADRO'
@@RECUADRO@@FIN_DEL_RECUADRO
cat > "$tmp/door" <<'FIN_DE_LA_ENTRADA'
@@ENTRADA@@FIN_DE_LA_ENTRADA
[ -z "$back" ] || cp "$saved/bin" "$saved/unit" "$saved/mdns" "$saved/inset" "$saved/door" "$tmp/"
python3 -I -B "$tmp/bin" --version > /dev/null

# No pisar una versión más reciente con un instalador guardado en el teléfono.
if [ -f "$bin" ] && [ -z "$back" ]; then
  python3 -I -B -c '
import re, sys
def version(path):
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("VERSION = "):
                return tuple(map(int, re.findall(r"[0-9]+", line)))
    return ()
if version(sys.argv[1]) > version(sys.argv[2]):
    sys.exit("Ya tienes una versión más reciente. No se cambió nada.")
' "$bin" "$tmp/bin"
fi
# Se guarda la que está puesta. Si se vuelve a instalar la misma, la guardada no se toca.
guardar() {
  mkdir -p "$tmp/old" && cp "$bin" "$tmp/old/bin" && cp "$unit" "$tmp/old/unit" && cp "$mdns" "$tmp/old/mdns" &&
    cp "$inset" "$tmp/old/inset" && cp "$door" "$tmp/old/door" && mkdir -p "$saved" && rm -f "$saved/bin" &&
    cp "$tmp/old/unit" "$tmp/old/mdns" "$tmp/old/inset" "$tmp/old/door" "$saved/" && cp "$tmp/old/bin" "$saved/bin"
}
salida() {
  [ -n "$back" ] || [ ! -s "$saved/bin" ] || echo "Para volver a la versión que tenías: sudo sh $([ -f "$0" ] && echo "$0" || echo install.sh) regresar"
}
if [ -f "$bin" ] && ! cmp -s "$bin" "$tmp/bin"; then
  guardar 2>/dev/null || echo "OJO: no se pudo guardar la versión anterior."
fi
install -m 755 "$tmp/bin" "$bin"
install -m 644 "$tmp/unit" "$unit"
install -D -m 644 "$tmp/mdns" "$mdns"
install -m 644 "$tmp/inset" "$inset"
install -m 644 "$tmp/door" "$door"
systemctl daemon-reload
systemctl enable tq-link 2>/dev/null
# El recuadro va aparte: si no se puede, lo demás funciona igual.
systemctl stop tq-recuadro.service 2>/dev/null || true
systemctl enable tq-recuadro.socket 2>/dev/null || true
systemctl restart tq-recuadro.socket || echo "OJO: el recuadro no quedó disponible. Tus cámaras funcionan igual."
systemctl restart tq-link
sleep 4
if systemctl is-active --quiet tq-link; then
  # Un puerto ocupado por otro programa también acepta conexiones TCP.
  # El hijo informa al servicio únicamente después de abrir su propio receptor.
  video_listo() {
    pid=$(systemctl show -p MainPID --value tq-link) || return 1
    python3 -I -B -c '
import json, os, socket, sys, time
path = "/run/tq-link/estado.json"
with open(path) as file:
    state = json.load(file)
if (state.get("pid") != int(sys.argv[1]) or state.get("entradaVideo") != 1937
        or time.time() - os.stat(path).st_mtime > 4):
    sys.exit(1)
socket.create_connection(("127.0.0.1", 1937), 2).close()
' "$pid" 2>/dev/null
  }
  n=0
  until video_listo; do
    if [ "$n" -ge 8 ]; then
      echo "OJO: TQ Link no confirmó la entrada de varias cámaras en el puerto 1937."
      journalctl -u tq-link -n 15 --no-pager -o cat
      salida
      exit 1
    fi
    n=$((n + 1))
    sleep 1
  done
  echo "TQ Link $("$bin" --version) está listo. Ya recibe varias cámaras a la vez."
  echo "En los próximos 10 minutos abre TQ Link en tu teléfono y toca Buscar mi BELABOX."
else
  echo "TQ Link no arrancó. Esto dice:"
  journalctl -u tq-link -n 15 --no-pager -o cat
  salida
  exit 1
fi
