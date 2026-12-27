#!/bin/sh
# ¿Aguanta esta BELABOX dos imágenes a la vez (una grande y otra en un recuadro)?
# Solo mide: no instala, no cambia BELABOX ni TQ Link y borra sus videos de prueba al terminar. Tarda unos 3 minutos.
#   sudo sh medir-recuadro.sh
set -u
[ "$(id -u)" = 0 ] || { echo "Falta sudo. Usa: sudo sh medir-recuadro.sh"; exit 1; }
if pgrep -x belacoder > /dev/null; then echo "Estás transmitiendo. Detén el directo y vuelve a correrlo."; exit 1; fi
command -v gst-launch-1.0 > /dev/null || { echo "Falta gst-launch-1.0: aquí no se puede medir."; exit 1; }
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT; trap 'exit 1' INT TERM
# En una PC no están las piezas de Rockchip. TQ_PC=1 sirve para ensayar este archivo, no para medir.
abre=mppvideodec h264=mpph264enc h265="mpph265enc zero-copy-pkt=0 qp-max=51 gop=60"
[ -z "${TQ_PC:-}" ] || { abre=avdec_h264; h264="x264enc speed-preset=ultrafast"; h265="videoconvert ! x265enc speed-preset=ultrafast"; }

echo "== Equipo"
[ -r /proc/device-tree/model ] && tr -d '\0' < /proc/device-tree/model && echo
. /etc/os-release && echo "$PRETTY_NAME"
gst-launch-1.0 --version | head -n 1
[ -x /usr/local/bin/tq-link ] && echo "TQ Link $(/usr/local/bin/tq-link --version)"
falta=
for x in "$abre" "${h264%% *}" "${h265%% *}" compositor rtmpsrc flvdemux flvmux h264parse videotestsrc; do
  gst-inspect-1.0 "$x" > /dev/null 2>&1 || falta="$falta $x"
done
[ -z "$falta" ] || { echo "Faltan piezas:$falta"; echo "RESULTADO: con lo que trae esta BELABOX no se puede. Mándame esto."; exit 1; }
gst-inspect-1.0 compositor > "$dir/c"
grep -q ignore-inactive-pads "$dir/c" && echo "Mezclador: ignora la que no llega" || echo "Mezclador: NO ignora la que no llega"
grep -q max-last-buffer-repeat "$dir/c" && echo "Mezclador: puede ocultar el recuadro" || echo "Mezclador: NO puede ocultar el recuadro"

calor() { t=0; for z in /sys/class/thermal/thermal_zone*/temp; do v=$(cat "$z" 2>/dev/null || echo 0); [ "$v" -gt "$t" ] && t=$v; done; echo $((t / 1000)); }
# corre NOMBRE CUADROS tubería: cuántos cuadros por segundo saca, o 0 si falló
corre() {
  nombre=$1 cuadros=$2; shift 2
  antes=$(date +%s%N)
  # shellcheck disable=SC2086
  if ! timeout 100 gst-launch-1.0 -q $* > "$dir/$nombre.txt" 2>&1; then echo "$nombre falló:" >&2; tail -n 3 "$dir/$nombre.txt" >&2; echo 0; return; fi
  echo $((cuadros * 1000000000 / ($(date +%s%N) - antes)))
}
echo "== Preparando dos videos de prueba"
[ "$(corre grande 900 "videotestsrc num-buffers=900 pattern=ball ! video/x-raw,format=NV12,width=1920,height=1080,framerate=30/1 ! $h264 ! h264parse ! flvmux ! filesink location=$dir/a.flv")" -gt 0 ] &&
[ "$(corre chico 900 "videotestsrc num-buffers=900 pattern=smpte ! video/x-raw,format=NV12,width=1280,height=720,framerate=30/1 ! $h264 ! h264parse ! flvmux ! filesink location=$dir/b.flv")" -gt 0 ] ||
  { echo "RESULTADO: no pude hacer los videos de prueba. Mándame esto."; exit 1; }
lee() { echo "filesrc location=$dir/$1.flv ! flvdemux ! h264parse ! $abre ! queue max-size-buffers=4"; }
mezcla="compositor name=m sink_1::xpos=1248 sink_1::ypos=48 sink_1::width=640 sink_1::height=360 ! video/x-raw,format=NV12,width=1920,height=1080,framerate=30/1 ! queue max-size-buffers=4"
sale="$h265 ! h265parse"
echo "== Midiendo (no la muevas ni la desconectes)"
echo "Temperatura al empezar: $(calor) °C"
una=$(corre una 900 "$(lee a) ! $sale ! fakesink sync=false")
echo "Una imagen, como ahora: hasta $una cuadros por segundo"
dos=$(corre dos 900 "$mezcla ! $sale ! fakesink sync=false $(lee a) ! m.sink_0 $(lee b) ! m.sink_1")
echo "Dos imágenes, con recuadro: hasta $dos cuadros por segundo"
echo "Temperatura al terminar: $(calor) °C"
if [ "$dos" -ge 60 ]; then echo "RESULTADO: alcanza bien (hacen falta 30 y sobra el doble). Mándame esto."
elif [ "$dos" -ge 40 ]; then echo "RESULTADO: alcanza justo. Mándame esto."
elif [ "$dos" -gt 0 ]; then echo "RESULTADO: así no alcanza. Mándame esto."
else echo "RESULTADO: no pudo mezclar. Mándame esto."; fi
