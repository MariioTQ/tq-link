# TQ Link para BELABOX

Suma los datos móviles de tus teléfonos Android a la transmisión de BELABOX. No modifica BELABOX y usa otro puerto, otras redes y otro anuncio que Moblink.

## Instalar o actualizar

Entra a tu BELABOX por SSH (`ssh user@belabox.local`) y pega:

    wget -q -O - https://raw.githubusercontent.com/MariioTQ/tq-link/main/install.sh | sudo sh

La contraseña la muestra BELABOX en su panel, en los ajustes de desarrollador.

## Vincular un teléfono (una sola vez)

1. Conecta el teléfono al mismo WiFi que la Box y deja sus datos móviles encendidos.
2. Antes de 10 minutos de instalar o de encender la Box, abre TQ Link y toca **Buscar sola (AUTO)**.

Después se conecta solo. Aparece en BELABOX como `mob01-Nombre`.

Durante esos 10 minutos puede vincularse cualquiera que esté en tu WiFi y tenga la app. Cada teléfono acuerda con la Box su propia clave, que nunca viaja por la red.

## Ver tus teléfonos en Kick Feed

En Kick Feed abre ⚙ → BELABOX Stats → **Conectar mi BELABOX**, copia el comando y pégalo por SSH. Para dejar de mandarlos:

    sudo tq-link kickfeed quitar

Se manda el nombre de cada teléfono, si está sumando, su velocidad, datos usados, batería, temperatura, compañía y señal. Nunca claves ni direcciones.

## Quitar

    wget -q -O - https://raw.githubusercontent.com/MariioTQ/tq-link/main/install.sh | sudo sh -s quitar

## Ver qué hace

    sudo journalctl -u tq-link -f

El estado queda en `/run/tq-link/estado.json`.

## Archivos

- `install.sh`: lo único que va a la Box. Se genera con `python3 armar.py`; no se edita a mano.
- `tq-link.py`, `tq-link.service`, `tq-link.avahi`, `instalador.sh`: las partes.
- `pruebas/`: `test_tq_link.py` y `test_instalador.py`.
