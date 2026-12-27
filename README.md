# TQ Link para BELABOX

Suma los datos móviles de tus teléfonos Android a la transmisión de BELABOX. No modifica BELABOX y usa otro puerto, otras redes y otro anuncio que Moblink.

## Instalar o actualizar

Entra a tu BELABOX por SSH (`ssh user@belabox.local`) y pega:

    wget -q -O - https://raw.githubusercontent.com/MariioTQ/tq-link/main/install.sh | sudo sh

La contraseña la muestra BELABOX en su panel, en los ajustes de desarrollador.

## Vincular un teléfono (una sola vez)

1. Conecta el teléfono al mismo WiFi que la Box y deja sus datos móviles encendidos.
2. Antes de 10 minutos de instalar o de encender la Box, abre TQ Link y toca **Buscar mi BELABOX**.

Después se conecta solo. Aparece en BELABOX como `mob01-Nombre`.

Durante esos 10 minutos puede vincularse cualquiera que esté en tu WiFi y tenga la app. Cada teléfono acuerda con la Box su propia clave, que nunca viaja por la red.

## Cámaras DJI

La app prende tu Pocket o Action por Bluetooth y la cámara manda su video directo a BELABOX. El teléfono no carga la imagen. BELABOX necesita un adaptador WiFi USB para las cámaras.

1. En el panel de BELABOX, pon ese adaptador en modo **Hotspot**, de preferencia en 5 GHz. Anota su nombre y su clave.
2. En el codificador elige `h265_rtmp_localhost_publish_live_30fps`.
3. Conecta el teléfono a ese WiFi y abre TQ Link. En **Cámaras DJI** toca **Agregar cámara DJI**.
4. Escribe la clave del WiFi. Solo se pide una vez.

Después basta el interruptor. Si apagas la cámara y la vuelves a prender, regresa sola. Se usa una a la vez, porque BELABOX recibe un solo video.

La Box le dice a la app el nombre de su WiFi, su dirección y cuánto video le llega. Nunca lee ni manda la clave.

## Verla y manejarla desde Kick Feed

En Kick Feed abre ⚙ → BELABOX Stats → **Conectar mi BELABOX**, copia el comando y pégalo por SSH. Para desconectarla:

    sudo tq-link kickfeed quitar

De cada teléfono se manda su nombre, si está sumando, velocidad, datos usados, batería, temperatura, compañía y señal. De tus cámaras DJI, el modelo, si está prendida, cómo va y su batería. Del WiFi, cable, módems USB y Moblink, solo cuánto sube cada uno. Nunca claves, nombres de WiFi ni direcciones.

Desde la 1.4.0, en Kick Feed también hay un control de TQ Link: prende y apaga las cámaras DJI, decide qué teléfonos suman y vincula u olvida teléfonos. La Box solo obedece esas órdenes, solo si vienen de tu Kick Feed, y nunca toca la configuración de BELABOX. Para que una cámara se prenda desde ahí, el teléfono necesita la app TQ Link abierta o en segundo plano.

Si un teléfono de Moblink está en el mismo WiFi que usa la Box para salir a internet, lo que se le manda también cuenta en ese WiFi, igual que en el panel de BELABOX. Con TQ Link eso ya se descuenta.

## Quitar

    wget -q -O - https://raw.githubusercontent.com/MariioTQ/tq-link/main/install.sh | sudo sh -s quitar

## Ver qué hace

    sudo journalctl -u tq-link -f

El estado queda en `/run/tq-link/estado.json`.

## Archivos

- `install.sh`: lo único que va a la Box. Se genera con `python3 armar.py`; no se edita a mano.
- `tq-link.py`, `tq-link.service`, `tq-link.avahi`, `instalador.sh`: las partes.
- `pruebas/`: `test_tq_link.py` y `test_instalador.py`.
