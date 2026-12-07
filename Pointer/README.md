# Trackpad y puntero de Mac D

Este módulo contiene la superficie táctil del iPhone y el cursor circular translúcido para la vista de la Mac. La [tarea 4.1 de OpenSpec](../openspec/changes/add-local-mac-control/tasks.md) sigue pendiente de conectarlos a una sesión autenticada.

Abre `Pointer/Package.swift` en Xcode y abre el Canvas de `Sources/MacDPointer/PointerPreview.swift` con un destino de iPhone. La vista previa usa una superficie de prueba clara y oscura. Arrastra en el trackpad para mover el cursor y toca una o dos veces para comprobar cada acción.

## Integración con la vista en vivo

- `RemoteTrackpad` emite desplazamientos relativos en puntos del iPhone, con el eje vertical positivo hacia abajo, y acciones de clic simple y doble. La distinción entre ambos clics usa el intervalo de doble toque de UIKit.
- La vista remota debe desactivar el trackpad al interrumpir el control y recrearlo con la identidad de cada sesión. Al desactivarse, el trackpad cancela sus gestos pendientes y deja de emitir acciones de VoiceOver.
- La sesión autenticada coordina los gestos con la Mac. La posición que confirma la Mac se expresa en valores de cero a uno desde la esquina superior izquierda de la pantalla capturada.
- `PointerOverlay` se superpone al mismo contenedor que la vista de video. Sitúa el cursor dentro de la imagen respetando las bandas del ajuste de proporción y se oculta al recibir `nil`.
- Para empezar, la imagen puede incluir el cursor de macOS. Si se activa el aro, la captura puede ocultar el cursor de macOS para que solo se muestre un puntero. Al aplicar zoom, video y aro deben compartir la misma transformación.

## Canal de control

- `PointerControlPacket` representa el acuse del primer cuadro, el movimiento relativo, el clic simple y el doble clic. Cada mensaje ocupa 12 bytes. `PointerControlReader` los recompone en orden a partir de fragmentos del canal y cierra el lector ante datos inválidos o incompletos al finalizar. [Formato binario](Sources/MacDPointer/PointerControlPacket.swift)
- La Mac asigna un UUID local después de autenticar y autorizar el canal. El mensaje viaja por ese canal y el controlador recibe el UUID que le corresponde. Cada reconexión usa un lector y un UUID nuevos.
- Después de `beginAuthorizedSession`, entrega los fragmentos en orden a `MacPointerController.receiveControlBytes(_:sessionID:)`. Un resultado `true` indica que el controlador aceptó el primer acuse del iPhone para la sesión vigente. Úsalo para actualizar el indicador de la Mac. Llama a `finishControlStream(sessionID:)` al recibir fin de flujo. Ambos métodos descartan notificaciones de sesiones anteriores. Ante datos inválidos o un fin de flujo incompleto, el controlador desactiva el control y devuelve el error para que el agente cierre el canal.
- En el iPhone, crea un `PointerControlSender` por canal autorizado. Desde `RemoteVideoPresentation.onFirstPresentation`, espera a `acknowledgeFirstPresentation()` antes de habilitar el trackpad. Entrega cada gesto a `enqueue(_:)` en la propia llamada de `RemoteTrackpad`. El emisor conserva el orden y limita a ocho las entradas pendientes, incluida la escritura en curso. Con la cola llena, descarta movimientos relativos adicionales. Si una acción de clic o teclado queda fuera de la cola, o falla una escritura, cierra el canal desde `onFailure`. Llama a `close()` al invalidar la sesión. El adaptador de escritura debe reaccionar a la cancelación.
- La Mac habilita el control de esa sesión al recibir el acuse y comprueba el permiso de Accesibilidad antes de publicar eventos.
- El controlador fija la pantalla principal y sus límites al comenzar. Si detecta un cambio de pantalla o de geometría, exige una sesión nueva. El agente debe vincular el controlador a la misma pantalla que captura el video.
- Al cerrar o revocar la sesión, bloquear la Mac o invalidar la captura, el agente debe llamar a `endSession`. La Mac descarta los eventos tardíos. El clic viaja como una acción completa y el controlador prepara tanto la pulsación como la liberación antes de publicar.

## Verificación

Desde la raíz de Mac D, `swift test --package-path Pointer` verifica geometría, reensamblado de mensajes y autorización del control. Las pruebas de macOS usan un publicador simulado y cubren el acuse del primer cuadro, el cierre con datos incompletos y los fragmentos tardíos tras revocar o reemplazar la sesión. El doble clic en Finder y el cierre de una sesión real se verifican en hardware tras conectar el canal cifrado.

En esa prueba, mueve el puntero y toca dos veces enseguida para comprobar que Finder abre la carpeta bajo su última posición. Cierra la sesión con el control activo y comprueba que un toque tardío no cambia Finder.
