# TQ Link para BELABOX

Suma los datos móviles de tus teléfonos Android a la transmisión de BELABOX. El modo habitual usa otro puerto, otras redes y otro anuncio que Moblink. La salida directa opcional añade un perfil de codificación.

## Instalar o actualizar

Esta es **TQ Link 1.15.2**. Desde la 1.15.0 se actualiza **con un botón**, sin SSH: en la app, Ajustes → **Actualizar Belabox**, o en la pestaña TQ Link de Kick Feed. La Belabox baja la versión nueva de este proyecto, revisa que sea original, la pone, y si no abre vuelve sola a la que tenías, con tus mismos ajustes. Necesita internet y estar **fuera del directo**: si estás transmitiendo, se niega.

La primera vez, y para llegar desde una anterior a la 1.15.0, se instala por SSH. La app de Android (prueba 0.6.182 y posteriores) ya trae este instalador y los pasos.

También puedes copiar `install.sh` de esta versión por SFTP a la carpeta de tu usuario en la Box con el nombre `tq-link-1.15.2.sh`. Entra por SSH (`ssh user@belabox.local`) y ejecuta los siguientes comandos.

    sudo sh tq-link-1.15.2.sh
    tq-link --version

Comprueba que diga `1.15.2`. Las apps desde la 0.6.167 son compatibles. El botón **Actualizar Belabox** de cada app ofrece la versión que salió con ella. Usa el archivo de esta versión tanto para instalar como para regresar. Las versiones 0.6.176 y 0.6.177 de Android incluyen el instalador anterior, 1.8.14.

Al final dice su versión y que ya recibe varias cámaras. Comprueba en Ajustes de TQ Link que aparece **1937**. Si el receptor falla, la app espera y el servicio vuelve a intentarlo. Para revisar el error:

    sudo journalctl -u tq-link -n 50 --no-pager

La contraseña la muestra BELABOX en su panel, en los ajustes de desarrollador.

## Vincular un teléfono (una sola vez)

1. Pon la Box y el teléfono en la misma red: la Box conectada al hotspot de ese teléfono, o los dos en el mismo WiFi. Deja encendidos los datos móviles.
2. Antes de 10 minutos de instalar o de encender la Box, abre TQ Link y toca **Buscar mi BELABOX**.

Después se conecta solo. Aparece en BELABOX como `mob01-Nombre`.

Durante esos 10 minutos puede vincularse cualquiera que esté en tu WiFi y tenga la app. Cada teléfono acuerda con la Box su propia clave, que nunca viaja por la red.

El teléfono que da el hotspot no necesita compartir sus datos aparte: la Box ya sale a internet por él.

## Cámaras y dron

Puedes tener varias cámaras conectadas a la vez y elegir en la app cuál sale al aire. La app prende tus DJI por Bluetooth y cada una manda su video directo a BELABOX: el teléfono no carga la imagen. BELABOX necesita un adaptador WiFi USB para las cámaras.

1. En el panel de BELABOX, pon ese adaptador en modo **Hotspot**, de preferencia en 5 GHz. Anota su nombre y su clave.
2. En el codificador elige `h265_rtmp_localhost_publish_live_30fps`.
3. Conecta el teléfono a ese WiFi y abre TQ Link. En **Cámaras** toca **Agregar cámara DJI**.
4. Escribe la clave del WiFi. Solo se pide una vez.

Después basta el interruptor. Si apagas la cámara y la vuelves a prender, regresa sola. No hace falta compartir tus datos: con el teléfono en ese WiFi la app ya sabe si llega el video.

En **WiFi de las cámaras** elige la red que usarán las DJI al encenderse o reconectarse. Para el WiFi propio de BELABOX puedes autorizar un hotspot concreto como respaldo. Si la app anterior quedó en **Automático**, vuelve a elegir tu red para fijarla. Las que ya transmiten continúan en su red hasta volver a conectar.

En **Ajustes** de cada cámara eliges:

- **Resolución y Mbps** (de 1 a 20), con la cámara apagada. Es lo que va de la cámara a BELABOX; lo que sale a tu directo lo decide BELABOX. Los del dron se ponen en DJI Fly.
- **Búfer** (de 0 a 5 segundos), cuando quieras. Guardar ese tanto de video puede cubrir un retraso de la red, a cambio de esa demora. Desde la 1.8.7, si tras una pausa llega primero toda la voz o todo el video, la Box intercala las dos pistas según su hora RTMP y conserva el orden dentro de cada una. Si una cámara va adelantada de las otras, súbele el suyo.
- **WiFi de la Belabox siempre atento.** Solo aparece si la antena por la que entran tus cámaras ahorra energía o sale a buscar otras redes: las dos cosas pueden entregar el video a tirones. Con poca señal (menos de −70 dBm) el sistema busca otras redes cada 30 segundos. Viene apagado. Al prenderlo la antena no ahorra energía y se cancela cada búsqueda mientras entra video por ahí. Si pierde su red la busca como siempre. Desde la 1.8.7, al apagar la opción se restaura el ahorro solo en las antenas donde TQ Link lo desactivó. La Box recuerda esas antenas en su carpeta privada aunque se reinicie el servicio. El registro caduca al reiniciar la Box. No todas las antenas lo permiten y en ese caso lo dice en la bitácora. Mientras esté prendido y haya cámaras, el panel de BELABOX puede enseñar una lista de redes vieja.
- **Por qué se paró el video.** Cada pausa de más de un segundo queda en la bitácora: de cuáles cámaras, cuánto duró y si en ese momento la Belabox buscaba otras redes. Si se paran todas a la vez y la Belabox no buscaba, revisa el teléfono que da el hotspot. Desde la 1.8.8, medio segundo después de que se para una cámara la Box le pregunta a ella y al aparato que da el WiFi, por cada antena. Con eso anota qué tramo falló: la antena, el hotspot o la cámara. También anota cuándo una antena se sale de su WiFi y quién la soltó.
- **Dos antenas en el mismo WiFi.** Con «WiFi de la Belabox siempre atento» prendido, si la antena por la que entra una cámara deja de alcanzarla y la otra sí la alcanza, la otra toma su lugar. Contesta por la misma dirección, así que la cámara sigue con la conexión que ya tenía y no hay que volver a prenderla. En una máquina virtual con NetworkManager, una antena sorda durante 30 segundos dejó 3.3 segundos sin video en lugar de 54. No sirve de nada si falla el hotspot completo. Agrega una regla y una ruta temporales (tabla 7789) y las quita un minuto después de que se va la cámara.
- **Mejor: que las cámaras entren directo a la Belabox.** Por el hotspot de un teléfono el video hace dos viajes por WiFi, de la cámara al teléfono y del teléfono a la Box. Con dos antenas, una puede crear su propio WiFi (botón «Hotspot mode» del panel de BELABOX) y la otra seguir en el hotspot. La app lo sugiere cuando se puede. En una máquina virtual con NetworkManager, con la cámara en el WiFi de la Box, dejar sorda 15 segundos la antena del hotspot y apagar el hotspot 8 segundos no causó ninguna pausa en su video.
  - Si Linux no sabe en qué país está, no deja crear WiFi de 5 GHz y el panel marca error. Desde la 1.8.9 la Box lo detecta y la app ofrece decirle el país de la red celular del teléfono. Se le dice al sistema solo si lo pides y solo si hace falta. No cambia ningún archivo de BELABOX: dura hasta que se apaga la Box, y el servicio lo repite al prender.
  - En ese WiFi se sabe con cuánta señal llega cada cámara. Si una deja de contestar, la bitácora lo dice, y también si se salió del WiFi.
- **Que crezca solo** (apagado de fábrica). Cuando el video llega más tarde que el búfer elegido, la Box le suma lo que hizo falta, hasta 2 segundos, para que el siguiente tirón igual ya no se note. Después de 3 minutos sin necesitarlo lo devuelve de a poco. Mientras crece, esa cámara se atrasa respecto a las demás: con la voz fija en otra, los labios se pueden desfasar.

**Dron, OBS u otra cámara RTMP:** en **Cámaras** toca **Agregar dron o cámara RTMP**. La app te da la dirección (y un QR) para escribirla en DJI Fly. El control del dron debe estar en el mismo WiFi. Tiene que mandar H.264; con H.265 la app te avisa.

## Cámaras por cable (desde la 1.10.0)

Hasta dos cámaras por USB (desde la 1.11.0) y otra por HDMI, junto con las inalámbricas. Se manejan desde la app (**Cámaras → Por cable**, desde la 0.6.180) y desde Kick Feed → TQ Link → **Por cable**. El límite es ese: una tercera cámara por USB se avisa y no se abre.

- **USB:** conecta la cámara con un cable de datos y elige **Webcam** en su pantalla. Tiene que mandar H.264 por USB, como las DJI. Con dos, conéctalas directo a la Box, en puertos separados y sin hub. Cada una se reconoce por su puerto y su número de serie: si cambias una por otra, la nueva sale aparte y apagada. Si dos se identifican igual (sin número de serie, o con el mismo), solo las distingue el puerto y lo avisa: no las cambies de lugar.
- **Por USB llega mucho más video** (desde la 1.15.1). Una DJI manda unos 40 Mbps por cable, casi diez veces lo que manda por WiFi. Para ir a la par de la inalámbrica, TQ Link guarda esos segundos en memoria: caben los 5 segundos del búfer más largo hasta con 80 Mbps. Si una manda todavía más, espera menos y se adelanta a la inalámbrica, pero no se corta.
- **Si dice «No manda imagen»** (más claro desde la 1.15.2), la cámara se ve y se abre, pero no entrega ni un cuadro. Apaga la cámara con su botón, préndela, conéctala y elige Webcam antes de prenderla en TQ Link. Si sigue igual, prueba otro cable de datos y otro puerto. El registro dice qué midió la Belabox: si le pidió el video y no llegó, si llegó algo que no se entiende, o si la Belabox no se lo pudo pedir. Una DJI puede servir un día y otro no: por ahora la conexión inalámbrica es la más probada.
- **Avisos de la 1.14.0.** Solo dice lo que la Box midió: el puerto se quedó sin corriente, la cámara entró a la velocidad más baja de USB, no anuncia video H.264, se desconectó tres veces o más en 5 minutos, o dos cámaras van por la misma entrada y no alcanza. Si no sabe la causa, dice que no contesta.
- **Lo demás que va por USB** (adaptador WiFi, módems, receptor de micrófono) no se toca: solo se abren los equipos que se identifican como cámara de video. Kick Feed avisa si una cámara comparte entrada con tu WiFi, o si el WiFi se desconecta mientras usas una por USB (suele ser falta de corriente).
- **HDMI:** por la entrada HDMI de la placa. La comprime el chip, a 1080p30.
- **A la par de la inalámbrica:** la de cable llega casi al instante. Espera el búfer de la inalámbrica más lo que tarda en llegar, que se mide comparando los dos micrófonos (empieza en 0.5 s mientras se mide). También se puede poner a mano, de 0 a 5 segundos.
- En BELABOX se queda el mismo modo de TQ Link. No elijas un modo `libuvch264` ni `hdmi`: esos abren la cámara ellos y TQ Link dirá que está ocupada.
- Cada una corre en su propio proceso (`tq-cable@.service`), sin red. Si falla, entra la de respaldo y se vuelve a abrir sola. Para ver el error: `sudo journalctl -u 'tq-cable@*' -n 50 --no-pager`.

**Qué pasa cuando algo falla:**

- Si se corta la cámara que va al aire, entra otra que esté conectada y, cuando la primera vuelve y lleva 5 segundos pareja, regresa sola. Se puede apagar en la app.
- Desde la 1.8.13, con **WiFi de la Belabox siempre atento** activo se evitan búsquedas mientras siga publicada la cámara, incluso durante una pausa de más de tres segundos. Una antena que pierde la red puede volver a buscarla. Cada relevo temporal caduca por cámara.
- Desde la 1.8.14 se separan también los primeros cuadros al encender o reconectar una cámara que envía varios al mismo tiempo. Si la red entrega una ráfaga atrasada, la salida directa recupera el ritmo de audio y video juntos. Cuando ya hay otro cuadro completo vencido puede saltar hasta él y descartar la voz anterior. `omitidos` en el registro cuenta los cuadros de video que se saltaron así. La imagen puede seguir quieta si el silencio supera el búfer y no hay otra cámara con imagen disponible.
- En la salida directa, desde la 1.8.7, tras 600 ms sin una imagen nueva después del búfer, la Box ya puede preparar el relevo si hay otra cámara con movimiento continuo. El mezclador espera a tener la otra imagen lista. Se respeta una ampliación manual del búfer.
- Se da preferencia a la siguiente cámara de la lista que esté lista para entrar.
- Si apagas tú la que está al aire, entra esa misma. Con «Si se corta, entra otra» apagado no entra ninguna: sale tu pantalla de espera hasta que elijas.
- Si no hay otra, se queda fijo el último cuadro completo. Puede ser ligeramente anterior a lo último que viste. BELABOX no se detiene. En cuanto la cámara vuelve a mandar, la imagen sigue: no espera al siguiente cuadro completo.
- Si en 20 segundos no volvió ninguna, se suelta la señal para que en OBS entre tu pantalla de espera.
- El sonido sale de la cámara al aire, o de la que tú fijes. Si el sonido de la fija no llega, se oye otra mientras vuelve, o silencio si así lo pides. La app te dice cuál suena de verdad. El dron nunca se usa solo como micrófono.
  - Desde la 1.8.10 los pedazos de voz van pegados uno tras otro aunque el WiFi llegue disparejo. Solo se salta o se repite uno (21 ms) cuando ya se separó de la imagen más de 45 ms. Si se calla la cámara del micrófono, el silencio entra a los 0.3 s para que BELABOX no detenga también la imagen.
  - La Box le avisa a la app cuando una cámara manda imagen sin sonido, cuando su sonido llega en silencio total o cuando no es AAC, y cuánto lleva el directo sin voz.
  - Desde la 1.8.11 mide el micrófono de cada cámara con el reloj de la propia cámara, así que un tropiezo del WiFi no se confunde con una falla del micrófono: qué tan fuerte suena, cuántas veces se quedó en silencio total, cuántas veces mandó imagen sin sonido y cuánto duró la peor. En la bitácora queda cuándo volvió y, una vez por conexión, qué manda cada cámara.
  - **Opcional y apagado**: si un micrófono pasa 3 segundos en silencio total, se oye otra cámara hasta que el primero suene 2 segundos seguidos. Si silencias tu micrófono a propósito, también se oirá la otra.
  - **Receptor de micrófonos por USB** (desde la 1.8.12, solo si lo eliges): conéctalo a la Belabox y su voz se oye con cualquier cámara, sin pasar por el Bluetooth ni por el WiFi de ellas. Sirve cualquier micrófono USB que Linux reconozca; una cámara o capturadora con video no se toca. Lo lee un proceso aparte (`tq-link oido`) con ALSA y el codificador AAC que BELABOX ya trae: si el aparato o su controlador fallan, el video sigue y se oye una cámara, salvo que pidas silencio.
    - La voz espera el búfer más largo de tus cámaras prendidas más un ajuste para los labios, de 0 a 3 segundos. Con un ajuste negativo la voz sale antes que la imagen, por si se oye tarde: si el búfer no alcanza, se atrasan las imágenes de todas las cámaras. El micrófono de cada cámara tiene su propio ajuste, desde Kick Feed. Usa el mismo búfer en todas. Si la cámara al aire también oye tu voz, la Belabox mide ese ajuste comparando cómo sube y baja el volumen en los dos micrófonos, y la app te lo propone. Nunca lo cambia sola.
    - El servicio recibe permiso para el audio (`char-alsa` y el grupo `audio`) y nada más.
  - Con el micrófono en automático y búferes distintos, al cambiar de cámara la voz se repite o se salta esa diferencia. Usa el mismo búfer en todas.

Apagar una entrada la desconecta en cuanto la Box recibe la orden. Si el teléfono pierde la conexión, detén también el envío en el dispositivo y revisa la salida en OBS. Para el dron o una voz fija conviene empezar con el mismo búfer en todas y comprobar la sincronía con una palmada.

## Recuadro (una cámara sobre otra)

Con dos cámaras conectadas, en Inicio prende **Recuadro**: una va en grande y la otra en chiquito. Con **Acomodar recuadro** lo arrastras, cambias su tamaño, su forma y su borde. Todo se ve al momento, sin reiniciar la transmisión. El botón grande de arriba intercambia la grande y la chica; el micrófono que fijaste no cambia.

Viene apagado y es opcional. **Pruébalo primero fuera del directo.** En el modo habitual por RTMP, así cuida tu transmisión.

- Las imágenes se juntan en un programa aparte (`tq-recuadro`), que solo existe mientras hay recuadro. No cambia el codificador ni los archivos de BELABOX.
- El video espera el búfer elegido antes de entrar al mezclador. Cada cuadro se copia en cuanto sale del chip y se muestra una vez, a su hora: la grande y la chica van las dos hasta a 30 cuadros por segundo, aunque el WiFi los entregue a brincos. Para los recuadros pequeños, se reduce primero en el formato original de la cámara y se añade transparencia al final. Si el formato o el conversor no lo permiten, se usa la conversión anterior. La primera vez se cronometran dos maneras de achicar, directo de la memoria del chip o sobre una copia, y se queda la que tarde menos en tu Box. Si se pierde ritmo en la salida durante dos segundos, se da prioridad a la grande. Tras cuatro segundos fluidos el recuadro vuelve a intentar la velocidad completa. Si se pausa la grande, la chica sigue moviéndose.
- Primero se prueba `copia` con un lienzo de 720p o 1080p según la cámara principal al abrir. El modo alternativo `chip` pide la reducción al chip y usa un lienzo de 720p. Ambos usan un decodificador por cámara. La tercera sigue llegando comprimida y se prepara al elegirla.
- Mientras se prepara, sigue la cámara directa. Se comprueban la salida, las imágenes nuevas y el dibujo de la segunda cámara antes de entrar con un cuadro completo. Si se atasca la mezcla, vuelve la cámara directa.
- En la 1.6.1 se recuerdan hasta ocho mediciones de tamaño por decodificador para evitar repetirlas al intercambiar cámaras. Si falla la copia intermedia, se prueba con la imagen original en ese mismo cuadro.
- Si siguen entrando cuadros y el decodificador del recuadro deja de entregarlos, la Box intenta recuperarlo por separado. Una reconexión cancela las reparaciones pendientes de la sesión anterior. Después de reabrir el decodificador hay que esperar un cuadro completo de la cámara.
- Si falta la imagen pequeña, se oculta y vuelve al recuperarse. Si se corta la principal y está activo el respaldo, puede entrar otra cámara. Sin señal de ninguna cámara, a los 20 segundos se da paso a la pantalla de espera.
- Al volver una cámara con la misma configuración se reutiliza su decodificador si sigue sano. En los intercambios, si la nueva imagen pequeña se está preparando y sigue llegando video, la Box puede conservar el par anterior hasta un cuadro más (unos 33 ms). Si se atora la principal vuelve la cámara directa.
- La voz conserva el búfer elegido para su cámara. Comprueba la sincronía con una palmada al activar la mezcla y al cambiar de fuente.

### Tapar el directo (1.8.0)

En la app, **Tapar** pone la imagen en negro y quita la voz al momento, sin cortar la transmisión. Sirve para dar una clave, entrar a un baño o cambiarle la batería a la única cámara: tapado, la señal sigue aunque no quede ninguna prendida. Puedes cambiar de cámara y mover el recuadro sin que se vea. La app solo dice «Directo tapado» cuando la Box confirma que ya no sale nada de tus cámaras.

- La tapa ya viene comprimida, así que no usa el chip ni el procesador, y funciona con el recuadro prendido, apagado o descompuesto.
- No es negro liso. Lleva un grano apenas visible, porque con negro liso la transmisión baja casi a cero y al destapar se perdían pedazos de imagen durante un par de segundos.
- Si se reinicia TQ Link sigue tapado. Si apagas y prendes la Belabox, se olvida.
- Al destapar solo sale lo que la cámara grabó **después** de que lo pediste. Lo que venía en el búfer, la última imagen de una cámara que se cortó y la voz de ese momento se descartan (1.8.1; la 1.8.0 podía enseñarlos). Por eso tarda lo de tu búfer más unos dos segundos, y con el recuadro puede llegar a tres. Mientras, la app dice «Destapando» y puedes arrepentirte.
- Si no hay ninguna cámara, espera 20 segundos y da paso a tu pantalla de espera.
- El espectador ve lo que pasó unos segundos antes. Tapar no borra lo que ya salió, y tampoco apaga lo que pongas en OBS.
- `sudo tq-link medir` comprueba que el decodificador de tu placa acepte la tapa.

### Achicar con el chip (opcional, 1.7.1)

El RK3588 trae un achicador de imágenes aparte (RGA). Con él, el procesador queda más libre y más fresco. Viene apagado. Para saber si sirve en tu Box, **sin transmitir y con el recuadro apagado**:

    sudo tq-link medir

Tarda poco más de un minuto. Primero revisa que se pueda tapar el directo. Luego hace dos cámaras de mentira, las junta con el mezclador de verdad y dice cuántos cuadros da y cuánto ocupa con el procesador y con el chip. No cambia nada. Si el chip conviene, se activa con:

    sudo tq-link chip

Y se quita con `sudo tq-link chip no`. Cuenta desde la próxima vez que prendas el recuadro. Las primeras imágenes de cada tamaño se comparan con las del procesador. Si no coinciden, si el chip da un error o si se atora algo, ese mismo cuadro lo hace el procesador y se sigue con él. Después de cualquier falla del recuadro no se vuelve a usar hasta reiniciar TQ Link.

### Salida directa experimental (desde la 1.7.0)

Pruébala fuera de un directo y conserva el instalador. La primera vez que arrancas con el instalador sin opciones se usa RTMP. Si ya tienes la salida especial, actualizar sin opciones la conserva.

Con el PiP habitual, la Box comprime la mezcla en H.264, la envía al puerto local 1935 y vuelve a abrirla para codificar el directo. En la prueba, el mezclador entrega la imagen ya preparada y el sonido por memoria compartida. BELABOX hace la compresión final. Las entradas de las cámaras siguen en 1937 y se manejan con los mismos controles de Android.

1. Detén la transmisión de BELABOX y anota tu perfil actual. Ejecuta `sudo sh tq-link-1.15.2.sh virtual`. Si falta alguna pieza, el instalador se detiene antes de cambiar la configuración. Guarda el mensaje.
2. Enciende las cámaras con TQ Link y espera a que llegue su video. Actualiza el panel de BELABOX y elige **TQ Link directo 1080p30** en los perfiles personalizados. Haz una transmisión de prueba a tu monitor. Si el perfil no aparece, vuelve al modo normal.
3. Con las dos a 1080p, 6 Mbps y el mismo búfer, graba una palmada, mueve las manos en ambas tomas y cambia de cámara diez veces. Prueba apagar y prender el recuadro. Desconecta y reconecta solo la pequeña, después prueba el dron en grande. Revisa la grabación y el Registro del PiP. Compara con RTMP a los mismos ajustes, en especial las imágenes nuevas, las pausas y la sincronía de la voz.
4. Para volver, detén la prueba, selecciona `h265_rtmp_localhost_publish_live_30fps` y ejecuta `sudo sh tq-link-1.15.2.sh normal`. La opción `regresar` también quita el perfil de prueba al restaurar la versión guardada.

**Límites.** La imagen se mantiene en 1920 × 1080 a 30 fps incluso con una sola cámara o una entrada de 720p. Se procesa audio AAC-LC mono o estéreo y se entrega sonido estéreo de 48 kHz. Si falta audio válido, se genera silencio. Las conexiones locales bajo `/run/tq-programa` son privadas para root y requieren que el codificador las pueda leer. Una confirmación significa que se entregó el cuadro a la salida local. La vista de OBS permite verificar que el codificador lo está leyendo.

En la bitácora busca «Lectores locales». Es normal que diga «sin lector» antes de iniciar la prueba. Con el perfil por memoria y el codificador en marcha deben aparecer «audio conectado» y «video conectado». En el Registro del PiP de la app 0.6.167 se ve como `directa=memoria lectores=2`. Eso indica que un lector local abrió ambos canales. En el modo V4L2 solo se mide la conexión del audio.

El mezclador sigue activo al apagar el recuadro. Si pierde la pequeña intenta recuperarla sola. Desde la 1.7.1, BELABOX no lee del mezclador sino de un programa chico aparte, `tq-salida`. Si el mezclador truena o se reinicia TQ Link, ese programa sigue mandando la última imagen y silencio hasta 20 segundos, y el codificador no se entera. Mientras no haya imagen se reintenta cada 2 segundos como máximo. Si apagas todas las cámaras o se agota la espera, se cierra la conexión de memoria para que entre tu pantalla de espera. Puede ser necesario iniciar otra vez la transmisión de prueba tras recuperar el video. Cambiar el perfil en BELABOX requiere detener la transmisión. Mantén el modo habitual para directos importantes hasta validar todo esto en tu Orange Pi.

**Opción avanzada.** `sudo sh tq-link-1.15.2.sh v4l2` usa una cámara virtual existente en `/dev/video42`, con etiqueta `TQ Link`, que debe aceptar NV12 a 1080p30. El sonido sigue por memoria. Requiere que el equipo ya tenga configurado el dispositivo virtual al arrancar. El instalador no carga módulos del núcleo ni modifica otras cámaras virtuales.

### Si vuelve a fallar

En la app abre **Inicio → Acomodar recuadro → Copiar diagnóstico del recuadro**. El informe indica si cada conexión de video sigue abierta, cuánto tiempo ha pasado desde el último cuadro y el último motivo de corte registrado. Una desconexión por sí sola no identifica su causa. La medición de retraso de entrada en la tarjeta de cada cámara es el peor valor reciente, no necesariamente el retraso actual.

**Registro del PiP** en Inicio o Ajustes conserva en el teléfono hasta 15 minutos de mediciones. Toca **Marcar este momento** al notar un tirón y guarda el archivo unos segundos después. El archivo incluye la entrada al mezclador, las imágenes leídas de la pequeña, cuánto tarda en reducirlas y si se está dando prioridad a la grande. No guarda video ni datos de acceso. Las mediciones se pierden si Android cierra el proceso.

Desde la 1.6.0 la Box lleva su propia bitácora con los últimos 150 sucesos, incluso sin teléfono conectado. Intenta guardarla cada 15 segundos y al cerrar. Si se va la luz o falla la tarjeta pueden faltar las últimas líneas. Un cierre sin despedida tiene varias causas posibles. La 1.6.1 guarda en segundo plano para que una escritura lenta no detenga los avisos a systemd. También oculta enlaces y llaves de transmisión al leer los registros anteriores.

Mientras transmites, el registro estima cuánto sube la Box por cada tipo de red. Son contadores de tráfico. Una bajada que coincide con un tirón es una pista para revisar la conexión. Por sí sola no demuestra qué le llegó al espectador. Si falla la lectura se omite la cifra hasta tener datos nuevos.

La versión 1.5.9 permite distinguir tres momentos de una pausa de al menos medio segundo.

- **Al recibir** mide cuánto pasó entre imágenes de la cámara al llegar a la Box. Si la conexión sigue abierta el contador de cortes puede quedar en cero.
- **Tras el búfer** mide cuánto pasó entre imágenes al terminar la espera que elegiste. El búfer puede cubrir una entrega a saltos. Si la cámara omitió imágenes, esperar más no las recupera. Cambiar el búfer también puede causar una pausa.
- **Grande y chica** miden cuánto pasó sin una imagen nueva de cada toma en la salida del mezclador. Una salida de 30 cuadros por segundo puede incluir repeticiones. Estas mediciones incluyen la preparación del recuadro.

Desde la 1.8.7, al volver el video tras una pausa de al menos 500 ms después del búfer, la bitácora compara los mismos dos cuadros. Si el reloj RTMP avanzó 33 ms y la Box tardó 2 s en recibir el siguiente cuadro, la entrega se atrasó. Si el reloj RTMP también avanzó 2 s, hay un salto en la propia señal. Para ahorrar espacio se registra como máximo una comparación cada 5 s por cámara. Se excluyen las reconexiones y las pausas por aumentar el búfer a mano.

El contador de cortes incluye los apagados desde la app. Se conserva al reconectar una cámara registrada mientras siga el mismo proceso de video. La bitácora indica «apagada por orden» si la orden de apagar llegó antes de cerrarse la conexión.

La Box guarda el intervalo más largo de los últimos 10 segundos en cada lectura. Un mismo tirón puede aparecer en varias líneas. La app distingue los cambios de cámara de las actualizaciones de fps y cuenta una sola vez cada medición. Una antena sin identificar solo aporta mediciones de señal cuando el sistema las ofrece. Nunca se utiliza para elegir la dirección de las cámaras.

La Box confirma la cámara principal del PiP al enviar el cuadro codificado al receptor local. Si faltan informes de video durante más de 3,5 segundos, la app avisa que faltan mediciones. Un silencio del control no demuestra que el directo esté detenido.

En la medición del mezclador, «entrada» cuenta lo que recibió de la cámara principal, «nueva» cuenta cuántas imágenes distintas tomó de esa cámara, «chica» cuenta cuántas imágenes distintas mostró el recuadro, «achica» es lo que tarda en prepararlas y «salida» cuenta los cuadros codificados, incluidos los repetidos. Si falta la entrada de una cámara, comprueba primero que se vean las dos por separado.

Para abrir el chip de video, ese programa corre como root, pero encerrado: sin red, sin permisos especiales, sin poder escribir en el sistema y sin ver otros aparatos. No se cambia ningún permiso de BELABOX. Para ver qué dice:

    sudo journalctl -u tq-recuadro -n 30 --no-pager

## Más sobre las cámaras

Las cámaras entran por el puerto 1937 con una llave propia de tu Box: otro equipo del mismo WiFi no puede meterse sin ella. En el modo habitual, TQ Link junta todo en una sola señal continua y se la pasa a BELABOX por su RTMP de siempre (puerto 1935). Si ya mandas otra cosa directo a ese puerto, TQ Link no se la quita: te avisa.

La Box le dice a la app el nombre de su WiFi, su dirección y cuánto video le llega. Nunca lee ni manda la clave del WiFi.

## Verla y manejarla desde Kick Feed

En Kick Feed abre ⚙ → BELABOX Stats → **Conectar mi BELABOX**, copia el comando y pégalo por SSH. Para desconectarla:

    sudo tq-link kickfeed quitar

De cada teléfono se manda su nombre, si está sumando, velocidad, datos usados, batería, temperatura, compañía y señal. De tus cámaras, el nombre, si está prendida, cómo llegan su video y su sonido, y su batería. De la Box, qué sale al aire, el recuadro, su temperatura y la señal de su WiFi. Del WiFi, cable, módems USB y Moblink, solo cuánto sube cada uno. Nunca claves, nombres de WiFi ni direcciones.

Desde la 1.4.0, en Kick Feed también hay un control de TQ Link: prende y apaga las cámaras DJI, decide qué teléfonos suman y vincula u olvida teléfonos. Desde la 1.9.0 también elige qué cámara va al aire, maneja el recuadro y de cuál se oye, y puede tapar el directo. La app de los teléfonos se entera al momento. La Box solo obedece esas órdenes, solo si vienen de tu Kick Feed, y nunca toca la configuración de BELABOX. Para que una cámara se prenda desde ahí, el teléfono necesita la app TQ Link abierta o en segundo plano.

Desde la 1.14.0 la Box también cuenta si de verdad está oyendo esas órdenes y cuál teléfono le da el hotspot (sin su dirección). Si se va el internet o cambia de red, se vuelve a conectar en cuanto regresa, sin esperar.

Desde la 1.15.0 también se actualiza y se regresa desde ahí, solo con la cuenta del dueño.

Si un teléfono de Moblink está en el mismo WiFi que usa la Box para salir a internet, lo que se le manda también cuenta en ese WiFi, igual que en el panel de BELABOX. Con TQ Link eso ya se descuenta.

## Volver a la versión anterior

Al actualizar se guarda el programa anterior. Si la nueva versión te falla y el instalador confirmó que guardó la anterior, puedes regresar sin internet y conservar tus ajustes: en la app, Ajustes → **Volver a la versión anterior**. Si regresas a una anterior a la 1.15.0 se va también el botón, y para volver a la nueva hará falta SSH. **Regresar quita el perfil de salida directa.** Si lo usas, primero detén la transmisión y selecciona `h265_rtmp_localhost_publish_live_30fps` en BELABOX.

    sudo sh tq-link-1.15.2.sh regresar

Hazlo fuera del directo: reinicia TQ Link unos segundos. Para volver a la nueva, ejecuta el archivo sin `regresar`.

## Cómo se actualiza con el botón

TQ Link corre sin permisos de administrador, así que no puede cambiarse a sí mismo. Cuando tocas el botón baja `install.sh` y lo entrega a `tq-actualizar`, un proceso aparte que systemd abre solo para eso y que sigue aunque TQ Link se reinicie a la mitad. Ese proceso no confía en quien le habla: solo atiende a TQ Link y solo corre un instalador que traiga la firma de este proyecto en su último renglón (`# TQ-FIRMA:`). La llave con la que se firma no está aquí; aquí solo está con qué comprobarla. El avance y el resultado quedan en `/run/tq-actualizar/estado.json`, y lo que dijo el instalador en `sudo journalctl -u 'tq-actualizar@*'`.

Después de cambiar algo: `python3 armar.py` y volver a firmar. Sin firma se puede instalar por SSH, pero no con el botón.

## Quitar

Con el instalador de esta versión en la Box, ejecuta:

    sudo sh tq-link-1.15.2.sh quitar

## Ver qué hace

    sudo journalctl -u tq-link -f

El estado queda en `/run/tq-link/estado.json`. La bitácora, en `/var/lib/tq-link/bitacora.json`.

Si TQ Link se queda pasmado un minuto entero, systemd lo vuelve a abrir solo y en el registro queda en qué parte se atoró. Desde la 1.7.1 lo mismo pasa con el mezclador del recuadro a los 5 segundos. Antes, uno completamente trabado no se podía cerrar ni dejaba abrir otro.

## Archivos

- `install.sh`: lo único que va a la Box. Se genera con `python3 armar.py`; no se edita a mano.
- `tq-link.py`, `tq-link.service`, `tq-link.avahi`, `tq-recuadro.service`, `tq-recuadro.socket`, `tq-salida.service` (solo se instala con la salida directa), `instalador.sh`: las partes.
- `python3 -B -m unittest discover -s pruebas` ejecuta las pruebas automáticas.
- `sudo python3 -B pruebas/de_verdad.py` prende Belabox de mentira con systemd de verdad y prueba el botón de punta a punta: actualizar, una versión que no abre, un instalador cambiado, apagarse de golpe a la mitad, regresar y quitar. Necesita Linux con `systemd-nspawn`.
- `python3 -B pruebas/horas.py 6` simula directos de seis horas con una a seis cámaras y dice cuánta memoria y procesador usan y si se atrasa la voz.
- `python3 -B pruebas/test_caos.py 200` simula doscientos directos con cortes, atorones, datos corruptos y órdenes al azar. Falla si hay más de 3 segundos sin imagen nueva habiendo una cámara sana, si la hora retrocede o si al final no queda todo como se pidió. Conviene correrlo después de cualquier cambio al video.
- `python3 -B pruebas/recuadro_pc.py` mezcla dos fuentes H.264 y comprueba los colores después de intercambiarlas y de reconectar una con la misma configuración. Simula que el decodificador de la pequeña se atasca al entregar o recibir cuadros. Requiere FFmpeg y GStreamer en Linux. Los dos modos se prueban con códecs de PC. El rendimiento del RK3588 se debe medir en la Box.

- `python3 -B pruebas/virtual_pc.py` comprueba la salida por memoria con tres entradas RTMP simuladas, los colores de las tomas, la voz, la reapertura del lector y la codificación HEVC/AAC en MPEG-TS. Requiere FFmpeg, ffprobe y GStreamer con shmsink, shmsrc, x265enc, voaacenc y un decodificador AAC. En PC se sustituye el codificador Rockchip y se omite el texto sobre la imagen.

Para simular una reducción costosa, ejecuta `TQ_TEST_ACHICA_MS=55 python3 -B pruebas/recuadro_pc.py`. También se prueba con 26 ms. El tiempo simulado incluye el trabajo real de reducción.
