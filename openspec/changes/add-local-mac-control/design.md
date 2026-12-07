# Design

## Context

Mac D tiene dos puntos de entrada SwiftUI y una primera implementación del descubrimiento en la red local. La sesión del prototipo usará una Mac despierta y desbloqueada y un iPhone en la misma red. Las bases de despliegue provisionales son macOS 15 e iOS 18. El criterio funcional está en la [propuesta](proposal.md) y el trabajo se sigue en [tasks.md](tasks.md).

## Goals / Non-Goals

- Validar en dos dispositivos físicos la cadena completa desde ver la Mac en la lista hasta abrir una carpeta en Finder.
- Establecer límites claros entre descubrimiento, confianza, imagen y entrada, con una misma sesión autenticada.
- Este diseño cubre el primer hito descrito en la propuesta.

## Decisions

### Estado de la sesión

El agente de la Mac decide si una sesión puede abrirse o seguir activa. El iPhone puede mostrar una Mac descubierta, pedir emparejamiento, esperar el primer cuadro o mostrar la vista en vivo. El control requiere además permiso para publicar eventos. Un bloqueo, una revocación, la pérdida del permiso de captura o una pérdida de red invalidan la sesión en el agente. El iPhone retira el estado en vivo y limpia la última imagen cuando detecta el cierre. La reconexión usa una sesión nueva.

### Descubrimiento y confianza

La Mac anuncia `_macd._tcp` cuando el usuario elige **Hacer visible**, y el iPhone lista cada anuncio como **Por emparejar** con `NWBrowser`. El nombre de Bonjour solo sirve para mostrar el equipo. La confianza se establece al emparejar, con el paquete `Pairing/` (`MacDPairing`), que comparten las dos apps.

Cada dispositivo tiene una clave P-256 en el llavero. Al iniciar, un certificado autofirmado con esa clave se une a ella con [`SecIdentityCreate`](https://developer.apple.com/documentation/security/secidentitycreate%28_:_:_:%29), disponible desde iOS 11.2 y macOS 10.12, así que no hacen falta las APIs de red de iOS 26. La única identidad de confianza es la huella, el SHA-256 de la `SubjectPublicKeyInfo`, que no cambia entre lanzamientos. El listener de `_macd._tcp` usa TLS 1.3 con la identidad de la Mac y exige certificado de cliente.

La Mac abre una ventana de emparejamiento con `openInvitation()`. El QR contiene `MACD1:` y base64url de un ID de invitación de 16 bytes, un secreto de 32 bytes y la huella de la Mac. Vale para una sola solicitud y caduca a los 120 segundos. Cualquier intento que nombre la invitación la consume, aunque falle la prueba. La prueba es un HMAC-SHA256 con el secreto sobre el ID y las dos huellas. Ambos equipos muestran el mismo código de seis dígitos. Solo **Aprobar** en la Mac concede el emparejamiento, y la Mac tiene 60 segundos para decidir. Cerrar la ventana invalida el código y rechaza la solicitud pendiente.

Cada lado guarda un elemento por par en `<service>.paired-devices`, con la huella como cuenta. La revocación de la tarea 2.4 (`revoke(_:)`) borra ese elemento y cierra las conexiones y canales del par. En 2.3, `verify` comprueba una Mac emparejada: si la Mac presenta otra identidad, la conexión falla con `identityMismatch` antes de enviar nada. Un equipo con el mismo nombre no supera esa comprobación.

En 2.4 el iPhone guarda un registro por huella, aunque dos Macs usen el mismo nombre. Una Mac encontrada con el nombre de una emparejada aparece como **Por verificar** hasta que `identify(at:among:)` demuestra qué identidad guardada responde. Solo esa identidad recibe la marca **Emparejada**. Si el equipo presenta otra identidad, la fila pierde la marca. Si la Mac responde que ya no reconoce el iPhone, el registro local se borra. Un fallo de red deja la fila en **Por verificar**. Tras un cambio de dirección, la reconexión fija la huella guardada con `openChannel(_:to:at:)` y la Mac comprueba la identidad del iPhone antes de autorizar el canal. Las dos identidades se verifican antes de abrir la sesión, sin un código nuevo.

`openChannel(_:to:at:)` en el iPhone y `PairingHost.channels` en la Mac entregan un `AuthorizedChannel` con un UUID nuevo en cada extremo. Es el mecanismo que usarán el video y el control, como describen los READMEs de [Pointer](../../../Pointer/README.md) y [Video](../../../Video/README.md). `revoke(_:)` borra el registro, cierra todas las conexiones de ese iPhone (canales, verificaciones y un emparejamiento en curso) y emite `deviceRevoked`. Después, solo un código nuevo y una aprobación nueva lo vuelven a emparejar. La Mac busca el iPhone y registra el canal en un solo paso del actor, así que una apertura que coincide con una revocación no queda abierta: se rechaza o la revocación la cierra.

Decisiones de Mac D que refinan el diseño. En macOS, las identidades van en el llavero de inicio de sesión, porque el de protección de datos exige un perfil de aprovisionamiento ([TN3137](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)) y sin él devuelve el error `-34018`. Ese llavero no separa los elementos de las apps de un mismo usuario, así que una app local de ese usuario podría añadir un iPhone de confianza. Al configurar la firma, habrá que migrar esos elementos al llavero de protección de datos o volver a emparejar. El [ejemplo de Apple](https://developer.apple.com/documentation/visionos/connecting-ipados-and-visionos-apps-over-the-local-network) confía en la primera conexión (TOFU, *trust on first use*), mientras que Mac D fija la huella que viene en el QR. El informe REA no determinó el protocolo en el aire: su QR de un solo uso y el llavero son propuestas. El formato del código, la prueba HMAC y los seis dígitos son decisiones de Mac D.

### Video y control

Probar primero dos conexiones TCP con TLS, una para video y otra para control, ligadas a la misma identidad y sesión. Así, el tráfico de video puede tener su propia cola. El agente inicia ScreenCaptureKit después de autorizar al cliente y comprobar el permiso. VideoToolbox codifica H.264 en tiempo real. Se limita la cola antes de codificar y se reinicia el decodificador con parámetros y cuadro clave cuando se recupera la sesión. El cliente presenta la imagen manteniendo la proporción de la pantalla seleccionada. [Captura de pantalla](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos) · [Codificación de baja latencia](https://developer.apple.com/documentation/videotoolbox/encoding-video-for-low-latency-conferencing)

`SessionChannelBinding` vincula dos canales ya autorizados. La Mac ofrece un valor aleatorio de 16 bytes por el canal de control. El iPhone lo devuelve como prefijo por el canal de video. La Mac acepta un solo video para esa oferta si la huella TLS del iPhone coincide, consume la oferta y responde con un byte de confirmación. La apertura tiene un plazo de 20 segundos por defecto medido con reloj monótono. Cada lado usa el UUID local del canal de control para identificar la sesión. El consumidor cierra ambos canales cuando termina la sesión. En la Mac libera la sesión mediante `close(sessionID:)`.

Tras vincular los canales, la Mac envía `SessionHostStatus` por control. El iPhone espera ese primer mensaje antes de iniciar el visor. La Mac indica si el control está permitido, si falta Accesibilidad, si falta Grabación de pantalla o si la prueba de pantalla está deshabilitada. Las actualizaciones de estado viajan de la Mac al iPhone y los mensajes del puntero viajan en sentido contrario. Sin Accesibilidad, el iPhone todavía confirma la presentación del primer cuadro y mantiene el trackpad deshabilitado.

La captura y el puntero comparten el identificador y los límites de la pantalla seleccionada. El agente termina la sesión si cambia esa pantalla, si pierde permiso de captura o si ScreenCaptureKit informa que la imagen dejó de estar disponible. También termina la sesión cuando detecta suspensión, salida de la sesión de consola o pérdida de uno de los dos canales. La prueba con captura real se habilita explícitamente en Debug hasta verificar en hardware el bloqueo con la pantalla despierta.

El flujo de video lleva un prefijo de longitud de cuatro bytes en orden de red por cuadro. El [formato del módulo de video](../../../Video/README.md) conserva los tiempos de presentación y los parámetros H.264. El lector se crea para una conexión ya autenticada, retiene como máximo un cuadro incompleto y descarta su estado al cerrar o al detectar datos inválidos.

Al presentar el primer cuadro, el iPhone lo confirma por el canal de control de esa sesión. A partir de esa confirmación, el trackpad táctil envía movimientos relativos y clics por el mismo canal. La Mac aplica los movimientos dentro de los límites de la pantalla principal y publica los clics con Core Graphics. Cada clic o doble clic es una acción completa en el agente, incluida la liberación del botón. Los mensajes se validan contra la sesión vigente antes de publicar eventos. [Permiso para publicar eventos](https://developer.apple.com/documentation/coregraphics/cgrequestposteventaccess%28%29)

El visor `RemoteVideoSurface` conserva la proporción de cada cuadro y atribuye su primera presentación a la sesión activa. La confirmación para el canal de control sale del evento de presentación de Metal en el iPhone físico. Al cerrar la sesión, se limpia la capa de video y se descartan cuadros tardíos de ese identificador. [Evento de presentación de Metal](https://developer.apple.com/documentation/metal/mtldrawable/addpresentedhandler%28_%3A%29)

### Medición

Registrar la duración desde **Conectar** hasta que se presenta la primera imagen, y desde un clic hasta que el iPhone muestra el cambio esperado. Medir ambos extremos de cada intervalo en el iPhone o mediante un video de la prueba. Usar `OSSignposter` para desglosar tiempos internos y comparar la conexión inicial y la reconexión. La separación entre la sesión lista y la primera imagen procede de la evidencia del [informe de REA](../../../REA-Duplicacion-del-iPhone.md). [Instrumentación con OSSignposter](https://developer.apple.com/documentation/os/recording-performance-data)

## Risks / Trade-offs

- Validar desde el primer día la firma de desarrollo en el iPhone y los permisos en ambas plataformas. El simulador sirve para compilar y revisar la interfaz. La firma, privacidad de red local, captura y publicación de eventos se verifican en hardware. [Ejecutar una app desde Xcode](https://developer.apple.com/documentation/xcode/building-and-running-an-app)
- Confirmar la detección de bloqueo y la limpieza de recursos en la Mac antes de dejar conectarse a un iPhone autorizado. Probar también pérdida de permisos y cortes de Wi-Fi.
- Con dos conexiones TCP, la pérdida de paquetes puede retrasar el video. La medición en una red normal y otra congestionada permite decidir cómo ajustar la cola, la resolución o el transporte.
