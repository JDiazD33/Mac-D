# Video H.264 de Mac D

`MacDVideo` codifica y decodifica cuadros con VideoToolbox. Representa cada cuadro como una unidad AVCC con su tiempo de presentación. Los cuadros clave llevan SPS, PPS y el tamaño del prefijo de cada unidad NAL. El decodificador produce buffers 420v para presentar en el cliente. [Codificación en tiempo real con VideoToolbox](https://developer.apple.com/documentation/videotoolbox/encoding-video-for-low-latency-conferencing)

## Uso en la sesión remota

- En macOS, `PrimaryDisplayCapture` selecciona la pantalla principal. Comprueba el permiso de grabación antes de enumerar pantallas y antes de iniciar el stream. Captura hasta 1920 × 1080 sin ampliar la imagen, a 30 fps por defecto y con el cursor de macOS visible. [Captura con ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)
- El agente debe llamar a `start` desde una sesión autorizada. Al cerrar, bloquear o revocar la sesión, debe invalidar sus resultados y esperar a `stop()`. Las funciones de entrega reciben cuadros codificados en una cola serial y deben regresar pronto.
- Con el canal de video autorizado, usa `start(framesPerSecond:showsCursor:writeFrame:onFailure:)`. `writeFrame` recibe un paquete completo y debe esperar a que termine su escritura. Mientras hay una escritura pendiente, la captura conserva solo una copia de la última muestra sin codificar. Cuando se invalide la sesión, cierra la conexión y espera a `stop()`. Si falla la escritura, `onFailure` informa al dueño de la sesión para que la cierre.
- Crea un codificador por pantalla y un decodificador por sesión. Ejecuta las llamadas secuenciales fuera del hilo de la interfaz. La primera implementación espera la salida de cada cuadro y permite forzar un cuadro clave.
- El puente `ScreenFrameEncoder` acepta muestras de captura en una cola serial. Descarta marcas de tiempo repetidas o atrasadas, completa la duración a partir de la tasa de cuadros cuando hace falta y fuerza un cuadro clave al cambiar el tamaño de la imagen.
- Cuando se interrumpa la secuencia, reinicia el decodificador y envía un cuadro clave nuevo con sus parámetros. Empareja cada resultado con la sesión vigente antes de mostrarlo.
- En Mac D, la confirmación que habilita el control corresponde al primer cuadro presentado en el iPhone. El resultado del códec precede a esa confirmación.

## Formato de cuadros

`H264FrameStream.encode` produce un prefijo de longitud `UInt32` en orden de red seguido de un paquete `H264FramePacket` versión 1. La longitud cuenta el paquete sin el prefijo y admite hasta 8 MiB. El paquete identifica si el cuadro es clave, conserva sus tiempos y lleva SPS y PPS cuando el codificador los proporciona. La tabla de campos y offsets vive junto a la [implementación](Sources/MacDVideo/H264FramePacket.swift).

Cada sesión de video autenticada tiene un `H264FrameStream.Reader` que recompone cuadros partidos o agrupados y se cierra ante datos inválidos. Con un canal nuevo, el receptor crea un lector y un decodificador y espera un cuadro clave con SPS y PPS para reanudar la imagen.

## Visor del iPhone

`VideoReceivePipeline` combina el lector y el decodificador para una conexión. `run(read:onFrame:)` solicita fragmentos y decodifica los cuadros completos en orden fuera del actor principal. Entrega la imagen más reciente de cada fragmento como un `DecodedVideoFrame` de solo lectura y espera su entrega antes de leer otra vez. El adaptador de lectura devuelve `nil` al final del flujo y debe desbloquear una lectura pendiente al cancelar.

`RemoteVideoPresentation` controla la vista del iPhone en el actor principal. Llama a `startReceiving(_:read:onEnd:)` con un UUID nuevo al vincular la conexión autenticada y monta `RemoteSessionVideoView` con ese objeto. Si se corta el flujo, el visor retira la última imagen y pasa al estado interrumpido antes de informar en `onEnd`. Al cerrar o invalidar la sesión explícitamente, llama a `end(_:interrupted:)` y cierra el canal. Si SwiftUI desmonta la vista, la capa también se retira y se descartan las confirmaciones de render pendientes. Si llegan varios cuadros mientras uno se está dibujando, conserva el más reciente de los pendientes.

Monta `RemoteSessionVideoView` dentro de un `NavigationStack` y pásale el nombre de la Mac autorizada y la acción de desconexión. La barra nativa mantiene su apariencia en iOS 18 y adopta Liquid Glass en iOS 26 o posterior al compilar con el SDK actual. Coloca el trackpad debajo del lienzo y habilítalo después de enviar el acuse de la primera presentación. [Guía de adopción de Apple](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass)

`VideoSessionState` distingue desconexión, espera, vista en vivo e interrupción. `RemoteVideoPresentation.onFirstPresentation` se emite una vez cuando Metal confirma que una imagen de la sesión activa apareció en pantalla. Usa ese evento para enviar el acuse por el canal de control. El simulador carece de la señal de presentación y el acuse se verifica en iPhone físico. [Confirmación de presentación con Metal](https://developer.apple.com/documentation/metal/mtldrawable/addpresentedhandler%28_%3A%29)

En la Mac, el panel de menús puede integrar `HostVideoSessionStatusView` con el estado de la sesión y el nombre autorizado del iPhone. Su botón entrega el UUID de esa sesión. El agente debe confirmar que sigue vigente, detener la captura y cerrar sus canales.

Al integrar los dos canales TLS, el agente debe vincular el canal de video con la sesión de control vigente del mismo par autenticado. El UUID local de un canal identifica solo esa conexión. Da a cada conexión un único lector cuando la entregues al consumidor de video o control. Si se cierra uno de los canales, invalida la sesión y el control antes de cerrar el otro y esperar a que termine la captura.

## Captura de audio del sistema

Con **Audio** activo, el agente abre un segundo flujo de ScreenCaptureKit sobre la pantalla compartida y registra una salida de tipo `.audio`. La captura de micrófono permanece desactivada. El agente conserva un paquete pendiente y uno en escritura. Un paquete nuevo reemplaza al pendiente si la red se retrasa. Cada paquete lleva PCM Float32 estéreo a 48 kHz y el tiempo de presentación de la muestra original. El cliente valida los paquetes de uno en uno. [Captura con ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)

El cliente reproduce ambos formatos PCM con un `AVAudioPlayerNode` por activación. Puede programar hasta 5760 muestras por canal (120 ms) y 12 paquetes. Al superar un límite, descarta lo programado y retoma con el paquete nuevo. Al silenciar o salir, detiene el reproductor, vacía la cola y libera la sesión de audio de iOS. Si falla la salida, el visor muestra **Audio no disponible** y permite reintentarlo. [Reproducción de PCM con AVAudioPlayerNode](https://developer.apple.com/documentation/avfaudio/avaudioplayernode)

Al arrancar el reproductor, la diferencia entre el PTS de audio y el PTS del último cuadro presentado en Metal determina una espera de 20 a 80 ms. El tiempo estimado del video sigue avanzando con el reloj monotónico del iPhone aunque la pantalla esté quieta. Estos límites son provisionales. Queda medir el desfase y su evolución durante un video de referencia en el XR.

## Verificación

Desde la raíz del proyecto, ejecuta `swift test --package-path Video`. Las pruebas usan cuadros grises sintéticos para comprobar el contenido decodificado, la recuperación de sincronización y el rechazo de datos AVCC mal formados. También cubren las dimensiones de salida, el orden de entrega si un cuadro llega antes de activar el stream y el reensamblado con entregas TCP parciales o agrupadas.

Para perfilar el códec, añade `os_signposts` en Instruments y busca el subsistema `com.macd.video` con la categoría `Codec`. El intervalo `H.264 encode` abarca la entrega del cuadro a VideoToolbox y la extracción del resultado. `H.264 decode` incluye la validación de la unidad y la creación del decodificador cuando cambian los parámetros. Mide por separado el tiempo hasta presentar el primer cuadro y la latencia visible de un clic. [Instrumentación con OSSignposter](https://developer.apple.com/documentation/os/recording-performance-data)

En una prueba física de Debug, añade `--session-diagnostics` a los argumentos de ejecución de ambos destinos. Para abrir el agente desde el Dock con el diagnóstico activo, ejecuta `defaults write com.macd.host SessionDiagnostics -bool YES`. Filtra el subsistema `com.macd.video` y la categoría `Session` en el registro de cada dispositivo. En la Mac, usa `log stream --level debug --predicate 'subsystem == "com.macd.video" AND category == "Session"'`. El identificador de sesión y el PTS permiten correlacionar el mismo cuadro. Los tiempos monotónicos se comparan dentro de cada dispositivo. El registro contiene metadatos técnicos de tiempo, tamaño y causa de cierre. Al terminar, desactiva el diagnóstico en el agente con `defaults write com.macd.host SessionDiagnostics -bool NO`.

Después de cerrar una sesión con el diagnóstico activo, el agente guarda el tramo más reciente en `~/Library/Application Support/MacD-Diagnostics/last-session.log`. El iPhone guarda su copia en el contenedor de Mac D. Cada cierre reemplaza el archivo anterior. Puedes extraer por USB la copia del XR con este comando.

```sh
xcrun devicectl device copy from --device Joaquin --domain-type appDataContainer \
  --domain-identifier com.macd.client --source Documents/MacD-Diagnostics/last-session.log \
  --destination "${TMPDIR}macd-xr-session.log"
```

Compara los dos registros desde la raíz del proyecto con `python3 Video/Tools/session_report.py "${TMPDIR}macd-xr-session.log"`. El tiempo hasta el primer cuadro se conserva aunque los eventos de arranque queden fuera del tramo reciente. El informe muestra la mediana y el máximo de cada etapa en el reloj de su dispositivo. Para los cuadros correlacionados, estima cuánto creció el retraso de entrega y presentación desde el primer cuadro común del tramo. Esa variación se calcula con intervalos de cada reloj. Para atribuirla a retransmisiones, compara el informe con los datos de TCP de la misma prueba.

El informe cuenta pausas de al menos 250 ms entre cuadros presentados que la Mac también registró, cuando hubo capturas intermedias. Identifica los intervalos que quedaron fuera de esa cobertura. También indica cuánto tiempo pasó desde el último cuadro nuevo hasta el cierre del XR. Si ese tramo alcanza el umbral, muestra cuántos cuadros se registraron con PTS posteriores en cada etapa. Los PTS identifican el orden de los cuadros entre los registros. Usa `--mac` para leer otra copia del registro de la Mac y `--pause-ms` para cambiar el umbral.

La [tarea 3.1](../openspec/changes/add-local-mac-control/tasks.md) continúa con la conexión de este módulo al agente y a la sesión cifrada. La captura real, la entrega de la primera imagen y la presentación en el iPhone se verifican en hardware.
