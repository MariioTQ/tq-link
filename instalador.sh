#!/bin/sh
# Instala TQ Link en BELABOX. Todo va dentro de este archivo: no descarga nada.
#   sudo sh install.sh          instala o actualiza
#   sudo sh install.sh virtual  prueba la salida directa en memoria
#   sudo sh install.sh v4l2     requiere la cámara virtual TQ Link en video42
#   sudo sh install.sh normal   deja la salida RTMP habitual
#   sudo sh install.sh regresar   vuelve a la versión que tenías antes de esta, con tus mismos ajustes
#   sudo sh install.sh quitar   lo retira y deja BELABOX como estaba
set -eu
bin=/usr/local/bin/tq-link
unit=/etc/systemd/system/tq-link.service
mdns=/etc/avahi/services/tq-link.service
inset=/etc/systemd/system/tq-recuadro.service
door=/etc/systemd/system/tq-recuadro.socket
saved=/usr/local/lib/tq-link   # la versión anterior completa, para poder regresar sin internet
mainconf=$unit.d/70-tq-virtual.conf
mixconf=$inset.d/70-tq-virtual.conf
cable=/etc/systemd/system/tq-cable@.service   # cámaras por USB o HDMI
plug=/etc/systemd/system/tq-cable.socket
shop=/etc/systemd/system/tq-actualizar@.service   # actualizar con un botón
bell=/etc/systemd/system/tq-actualizar.socket
keeper=/etc/systemd/system/tq-salida.service   # solo con la salida directa
profiles=/usr/share/belacoder/pipelines/custom
profile="$profiles/TQ Link directo 1080p30"
mode=
me=$([ -f "$0" ] && echo "$0" || echo install.sh)

[ "$(id -u)" = 0 ] || { echo "Falta sudo. Usa: sudo sh install.sh"; exit 1; }

retirar_perfil() {
  if [ -f "$keeper" ]; then
    systemctl disable --now tq-salida.service 2>/dev/null || true
    rm -f "$keeper"
    rm -rf /var/cache/tq-salida
  fi
  for item in "$mainconf" "$mixconf"; do
    if [ -f "$item" ] && grep -qx '# TQ Link virtual' "$item"; then rm -f "$item"; fi
  done
  if [ -f "$profile" ] && grep -qF 'socket-path=/run/tq-programa/audio ' "$profile"; then rm -f "$profile"; fi
}
[ $# -le 1 ] || { echo "Usa una sola opción."; exit 1; }
if [ -f "$mixconf" ] || [ -f "$mainconf" ] || [ "${1:-}" = virtual ] || [ "${1:-}" = v4l2 ]; then
  if pgrep -x belacoder >/dev/null 2>&1; then
    echo "Detén el directo en BELABOX antes de cambiar la salida."
    exit 1
  fi
fi
# Instalar reinicia la entrada de tus cámaras unos segundos. Si TQ Link ya no anda no hay nada que cortar: ahí sí se puede.
if [ "${1:-}" != quitar ] && [ -f "$bin" ] && pgrep -x belacoder >/dev/null 2>&1 && systemctl is-active --quiet tq-link; then
  echo "Estás transmitiendo y esto cortaría tus cámaras unos segundos. Detén el directo en BELABOX y vuelve a intentarlo."
  exit 1
fi
if [ "${1:-}" = quitar ]; then
  systemctl disable --now tq-link 2>/dev/null || true
  systemctl disable --now tq-recuadro.socket 2>/dev/null || true
  systemctl stop tq-recuadro.service 2>/dev/null || true
  systemctl disable --now tq-cable.socket 2>/dev/null || true
  systemctl disable --now tq-actualizar.socket 2>/dev/null || true
  retirar_perfil
  rm -f "$bin" "$unit" "$mdns" "$inset" "$door" "$cable" "$plug" "$shop" "$bell"
  rm -rf /var/lib/private/tq-link /var/lib/tq-link /var/cache/tq-recuadro /run/tq-recuadro /var/cache/tq-cable /run/tq-cable /run/tq-actualizar "$saved"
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
elif [ "${1:-}" = virtual ]; then
  mode=memoria
elif [ "${1:-}" = v4l2 ]; then
  mode=v4l2
elif [ "${1:-normal}" != normal ]; then
  echo "Opción desconocida: $1"
  exit 1
elif [ $# = 0 ] && [ -f "$mixconf" ]; then
  # Actualizar no cambia lo que ya estaba elegido.
  mode=$(sed -n 's/^Environment=TQ_VIRTUAL=\(memoria\|v4l2\)$/\1/p' "$mixconf" | head -n 1)
  [ -n "$mode" ] || { echo "No reconozco $mixconf. No se cambió nada."; exit 1; }
  echo "Se conserva la salida directa de prueba. Para quitarla: sudo sh $me normal"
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
cat > "$tmp/cable" <<'FIN_DEL_CABLE'
@@CABLE@@FIN_DEL_CABLE
cat > "$tmp/plug" <<'FIN_DEL_ENCHUFE'
@@ENCHUFE@@FIN_DEL_ENCHUFE
cat > "$tmp/shop" <<'FIN_DEL_TALLER'
@@TALLER@@FIN_DEL_TALLER
cat > "$tmp/bell" <<'FIN_DEL_BOTON'
@@BOTON@@FIN_DEL_BOTON
cat > "$tmp/keeper" <<'FIN_DE_LA_SALIDA'
@@SALIDA@@FIN_DE_LA_SALIDA
# Un grupo que no existe impediría abrir TQ Link.
getent group audio > /dev/null || sed -i '/^SupplementaryGroups=audio$/d' "$tmp/unit"
[ -z "$back" ] || cp "$saved/bin" "$saved/unit" "$saved/mdns" "$saved/inset" "$saved/door" "$tmp/"
if [ -n "$back" ]; then   # antes de la 1.10.0 no había cámaras por cable, y antes de la 1.15.0 no había botón
  rm -f "$tmp/cable" "$tmp/plug" "$tmp/shop" "$tmp/bell"
  if [ -s "$saved/cable" ] && [ -s "$saved/plug" ]; then cp "$saved/cable" "$saved/plug" "$tmp/"; fi
  if [ -s "$saved/shop" ] && [ -s "$saved/bell" ]; then cp "$saved/shop" "$saved/bell" "$tmp/"; fi
fi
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
if [ -n "$mode" ]; then
  for item in "$mainconf" "$mixconf"; do
    if [ -e "$item" ] && ! grep -qx '# TQ Link virtual' "$item"; then
      echo "Ya existe otra configuración en $item. No se cambió nada."
      exit 1
    fi
  done
  if [ -e "$profile" ] && ! grep -qF 'socket-path=/run/tq-programa/audio ' "$profile"; then
    echo "Ya existe otro perfil con ese nombre. No se cambió nada."
    exit 1
  fi
  python3 -I -B "$tmp/bin" perfil "$mode" > "$tmp/perfil"
  grep -qF 'socket-path=/run/tq-programa/audio ' "$tmp/perfil" || exit 1
  printf '# TQ Link virtual\n[Service]\nEnvironment=TQ_VIRTUAL=%s\n' "$mode" > "$tmp/mainconf"
  cp "$tmp/mainconf" "$tmp/mixconf"
  sed -i "s/^\[Service\]\$/[Service]\nEnvironment=TQ_VIRTUAL=$mode/" "$tmp/keeper"
  if [ "$mode" = v4l2 ]; then sed -i 's/^DevicePolicy=closed$/DevicePolicy=closed\nDeviceAllow=\/dev\/video42 rw/' "$tmp/keeper"; fi
  grep -qx "Environment=TQ_VIRTUAL=$mode" "$tmp/keeper" || exit 1
fi
# Se guarda la que está puesta. Si se vuelve a instalar la misma, la guardada no se toca.
guardar() {
  mkdir -p "$tmp/old" && cp "$bin" "$tmp/old/bin" && cp "$unit" "$tmp/old/unit" && cp "$mdns" "$tmp/old/mdns" &&
    cp "$inset" "$tmp/old/inset" && cp "$door" "$tmp/old/door" && mkdir -p "$saved" && rm -f "$saved/bin" "$saved/cable" "$saved/plug" "$saved/shop" "$saved/bell" &&
    { [ ! -f "$cable" ] || [ ! -f "$plug" ] || { cp "$cable" "$saved/cable" && cp "$plug" "$saved/plug"; }; } &&
    { [ ! -f "$shop" ] || [ ! -f "$bell" ] || { cp "$shop" "$saved/shop" && cp "$bell" "$saved/bell"; }; } &&
    cp "$tmp/old/unit" "$tmp/old/mdns" "$tmp/old/inset" "$tmp/old/door" "$saved/" && cp "$tmp/old/bin" "$saved/bin"
}
salida() {
  [ -n "$back" ] || [ ! -s "$saved/bin" ] || echo "Para volver a la versión que tenías: sudo sh $me regresar"
}
# Desde aquí se termina aunque se corte la conexión: ni la despedida de la terminal ni no poder escribir en ella lo detienen.
trap '' HUP PIPE
echo() { command echo "$@" 2>/dev/null || :; }
# Cada archivo se cambia de un solo golpe: si se va la luz queda el de antes o el nuevo, nunca uno a la mitad.
poner() {
  install -m "$1" "$2" "$3.nuevo" && mv -f "$3.nuevo" "$3"
}
poner_todo() {
  poner 755 "$1/bin" "$bin" && poner 644 "$1/unit" "$unit" && mkdir -p "${mdns%/*}" && poner 644 "$1/mdns" "$mdns" &&
    poner 644 "$1/inset" "$inset" && poner 644 "$1/door" "$door" || return 1
  if [ -s "$1/plug" ]; then
    poner 644 "$1/cable" "$cable" && poner 644 "$1/plug" "$plug" || return 1
  elif [ -f "$plug" ]; then
    systemctl disable --now tq-cable.socket 2>/dev/null || true
    rm -f "$cable" "$plug"
  fi
  if [ -s "$1/bell" ]; then
    poner 644 "$1/shop" "$shop" && poner 644 "$1/bell" "$bell" || return 1
  elif [ -f "$bell" ]; then
    systemctl disable --now tq-actualizar.socket 2>/dev/null || true
    rm -f "$shop" "$bell"
  fi
  sync 2>/dev/null || true
  systemctl daemon-reload
}
if [ -f "$bin" ] && ! cmp -s "$bin" "$tmp/bin"; then
  guardar 2>/dev/null || echo "OJO: no se pudo guardar la versión anterior."
fi
if [ -n "$mode" ] || [ -f "$mixconf" ] || [ -f "$mainconf" ] || [ -f "$keeper" ]; then   # aunque una instalación haya quedado a medias
  # El servicio anterior debe soltar la memoria con su propia versión y sus propios permisos.
  systemctl stop tq-link tq-recuadro.socket tq-recuadro.service 2>/dev/null || true
  retirar_perfil
fi
if [ -n "$mode" ]; then
  mkdir -p "$unit.d" "$inset.d" "$profiles"
  poner 644 "$tmp/perfil" "$profile"
  poner 644 "$tmp/mainconf" "$mainconf"
  poner 644 "$tmp/mixconf" "$mixconf"
  poner 644 "$tmp/keeper" "$keeper"
fi
poner_todo "$tmp"
# Las cámaras por cable van aparte: si no se puede, las inalámbricas funcionan igual.
if [ -f "$plug" ]; then
  systemctl enable tq-cable.socket 2>/dev/null || true
  systemctl restart tq-cable.socket || echo "OJO: las cámaras por cable no quedaron disponibles. Las demás funcionan igual."
fi
# Lo mismo con el botón: sin él se sigue pudiendo actualizar como siempre.
if [ -f "$bell" ]; then
  # Regresar con el botón usa este mismo archivo, sin internet.
  [ -n "$back" ] || [ ! -f "$0" ] || ! grep -q '^# TQ-FIRMA:' "$0" || { mkdir -p "$saved" && poner 644 "$0" "$saved/instalador"; } 2>/dev/null || echo "OJO: no se pudo guardar este instalador en la Belabox."
  systemctl enable tq-actualizar.socket 2>/dev/null || true
  systemctl restart tq-actualizar.socket || echo "OJO: el botón para actualizar no quedó disponible. Lo demás funciona igual."
fi
systemctl enable tq-link 2>/dev/null
# El recuadro va aparte: si no se puede, lo demás funciona igual.
systemctl stop tq-recuadro.service 2>/dev/null || true
systemctl enable tq-recuadro.socket 2>/dev/null || true
sostener() {
  [ -n "$mode" ] || return 0
  systemctl enable tq-salida.service 2>/dev/null
  systemctl restart tq-salida.service || return 1
  n=0
  until [ -S /run/tq-programa/entrada ]; do
    [ "$n" -lt 20 ] || { journalctl -u tq-salida -n 8 --no-pager -o cat || true; return 1; }
    n=$((n + 1))
    sleep 1
  done
}
fallo=
if [ -n "$mode" ] && { ! systemctl restart tq-recuadro.socket || ! sostener; }; then
  # Que una prueba fallida nunca deje la Belabox sin TQ Link.
  echo "Falló la salida directa. Se vuelve sola a la de siempre."
  systemctl stop tq-recuadro.socket tq-recuadro.service 2>/dev/null || true
  retirar_perfil
  systemctl daemon-reload
  fallo=1
  mode=
fi
if [ -z "$mode" ] && ! systemctl restart tq-recuadro.socket; then
  echo "OJO: el recuadro no quedó disponible. Tus cámaras funcionan igual."
fi
# Si la nueva no abre, se deja sola la que tenías: la Belabox nunca se queda sin TQ Link por actualizar.
rescatar() {
  [ -z "$back$mode" ] && [ -s "$saved/bin" ] && ! cmp -s "$saved/bin" "$tmp/bin" || return 0
  echo "Se vuelve a poner la versión que tenías..."
  poner_todo "$saved" || { echo "No se pudo. Inténtalo con: sudo sh $me regresar"; return 0; }
  [ ! -f "$plug" ] || systemctl restart tq-cable.socket 2>/dev/null || true
  [ ! -f "$bell" ] || systemctl restart tq-actualizar.socket 2>/dev/null || true
  systemctl stop tq-recuadro.service 2>/dev/null || true
  systemctl restart tq-recuadro.socket 2>/dev/null || true
  systemctl restart tq-link || true
  sleep 4
  if systemctl is-active --quiet tq-link; then
    echo "Listo: quedó la TQ Link $("$bin" --version) que ya tenías, con tus mismos ajustes. La nueva no se instaló."
  else
    echo "Tampoco abrió. Reinicia la Belabox y, si sigue igual: sudo sh $me regresar"
  fi
}
systemctl restart tq-link || true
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
    if [ "$n" -ge 20 ]; then
      echo "OJO: TQ Link no confirmó la entrada de varias cámaras en el puerto 1937."
      journalctl -u tq-link -n 15 --no-pager -o cat || true
      salida
      rescatar
      exit 1
    fi
    n=$((n + 1))
    sleep 1
  done
  echo "TQ Link $("$bin" --version) está listo. Ya recibe varias cámaras a la vez."
  if [ -n "$fallo" ]; then
    echo "La salida directa NO quedó. En BELABOX elige h265_rtmp_localhost_publish_live_30fps."
    exit 1
  elif [ -n "$mode" ]; then
    echo "Prueba por $mode. Enciende primero las cámaras y elige TQ Link directo 1080p30 en BELABOX."
    echo "Para volver al RTMP usa este archivo con la opción normal y el perfil h265_rtmp_localhost_publish_live_30fps."
  elif [ $# != 0 ]; then
    echo "En BELABOX elige h265_rtmp_localhost_publish_live_30fps."
  fi
  echo "En los próximos 10 minutos abre TQ Link en tu teléfono y toca Buscar mi BELABOX."
else
  echo "TQ Link no arrancó. Esto dice:"
  journalctl -u tq-link -n 15 --no-pager -o cat || true
  salida
  rescatar
  exit 1
fi
