# Design

## Context

El [prototipo](../add-local-mac-control/design.md) usa dos canales TCP/TLS ligados a la misma sesión. El video tiene una cola acotada antes de codificar y un límite de ráfagas H.264. El XR activa el control cuando Metal presenta el primer cuadro y la Mac confirma Accesibilidad. En el agente, cerrar cualquiera de los dos canales termina la sesión.

El 21 de noviembre, una sesión física de unos 71 s usó Wi‑Fi e IPv6. La Mac registró 3,20 MB salientes y 133 kB retransmitidos en el canal de video, con un RTT resumido de 8 ms. Se registraron varios reintentos del mismo segmento entre las 10:31:57 y 10:32:01. A las 10:32:59, el canal de control recibió un reinicio desde el otro extremo. Las retransmisiones explican cómo pueden quedar retenidos cuadros siguientes en TCP. El motivo del cierre necesita correlación con el XR. [TCP, RFC 9293](https://www.rfc-editor.org/rfc/rfc9293.html#section-2.2)

## Goals / Non-Goals

- Medir una sesión física de extremo a extremo y atribuir sus pausas y cierres antes de ajustar el transporte.
- Incorporar toque directo, teclado y audio en la sesión existente entre un iPhone y la pantalla principal de una Mac en la misma red local.
- Plantear la voz como un cambio posterior con selección explícita de dispositivo y dirección.

## Decisions

### Diagnóstico y recuperación

Registrar marcas monotónicas por sesión para el primer cuadro y los intervalos de captura, escritura, recepción, decodificación y presentación. Correlacionar los dos relojes con mensajes de ida y vuelta o con la secuencia de cuadros. Registrar la primera razón de cierre y el canal afectado mediante estados acotados, como cierre manual, bloqueo, pérdida de permiso, error de captura, espera de escritura, error de decodificación o cierre de transporte. Los registros contienen tiempos, tamaños y estados técnicos. Se comparan con la ruta, RTT y retransmisiones del sistema.

Durante el mismo movimiento de Finder, comparar red estable, congestión breve y corte de Wi‑Fi. Una pantalla quieta puede producir muestras inactivas en ScreenCaptureKit, así que la frescura se determina con progreso de captura y tiempos de los cuadros, junto con actividad o latido del canal de control. Con los canales sanos, mostrar el retraso confirmado, suspender la entrada temporalmente y continuar al presentar la imagen vigente. Si se pierde un canal, terminar la sesión y ofrecer reconectar con la identidad guardada y canales nuevos.

Ajustar según la etapa medida. Si el retraso se acumula antes de codificar, mantener solo la muestra sin codificar más reciente. Si se acumula al enviar, probar ajustes de tasa y cadencia, y mantener la secuencia necesaria para decodificar H.264. Si la espera aparece tras decodificar, presentar el último cuadro decodificado disponible y medir la espera del drawable de Metal. Evaluar un cambio de transporte después de comparar las mediciones con estos ajustes.

### Control negociado y toque directo

Mantener el canal `control` actual y añadir una versión de control negociada en una apertura autenticada separada. El formato inicial es estricto con claves y valores desconocidos. `ChannelKind` permite un nombre nuevo y los agentes previos cierran los tipos que carecen de consumidor. El cliente puede intentar la versión nueva una vez y usar `control` si el agente cierra esa apertura por falta de compatibilidad. Un rechazo de identidad o confianza termina el intento. Los eventos nuevos usan mensajes tipados con longitud acotada, en el orden del canal de control. La Mac comprueba la sesión, el primer cuadro y el permiso antes de publicar cada acción.

Usar el mismo rectángulo que dibuja `RemoteVideoSurface`: normalizar la posición dentro de la imagen y mapearla a los límites lógicos de la pantalla capturada. Así la proporción, Retina y la rotación conservan el punto tocado. La posición y el clic viajan juntos y se publican como una sola acción en la Mac. El modo Trackpad reutiliza la entrada relativa actual.

### Teclado

Abrir un campo de entrada nativo del iPhone por acción explícita durante la sesión. Confirmar localmente las composiciones de texto antes de enviar Unicode. Representar Retorno, Borrar y flechas como acciones de tecla con pulsación y liberación. La aplicación enfocada de la Mac determina cómo interpreta esas acciones. Verificar en TextEdit antes de ampliar a aplicaciones con atajos o manejo propio de teclas. [Composición de texto en iOS](https://developer.apple.com/documentation/uikit/uitextinput/markedtextrange) · [Eventos Unicode en macOS](https://developer.apple.com/documentation/coregraphics/cgevent/keyboardsetunicodestring%28stringlength%3Aunicodestring%3A%29)

### Audio del sistema

Con un control de audio activo en el XR y la autorización vigente en la Mac, capturar la salida del sistema con ScreenCaptureKit. Vincular un canal opcional de audio a la misma identidad y sesión mediante una oferta de un solo uso. Usar colas acotadas e independientes del video y del control. Conservar marcas de presentación para sincronizar ambos medios con un búfer corto en el iPhone. Vaciar el búfer en cuanto llegue una orden de silencio o termine la sesión. Mantener la captura de micrófono desactivada. [Captura de pantalla y audio en macOS](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)

## Risks / Trade-offs

- Las retransmisiones explican parte de las pausas y pueden coexistir con lentitud de codificación o dibujo. La comparación usa los mismos gestos y marcas de tiempo en ambos extremos.
- Las aplicaciones de Mac pueden interpretar códigos de tecla en lugar del texto Unicode del evento. TextEdit y Finder delimitan la primera verificación.
- La continuidad del audio y la sincronía requieren un búfer, con un costo de latencia. Medir el desfase con un video de referencia y descartar audio atrasado según ese resultado.

## Migration Plan

Completar la medición física del prototipo, probar la compatibilidad del control entre versiones y activar las funciones por capacidad negociada. Ante un fallo en una extensión, las versiones conocidas pueden seguir usando el control relativo y video del prototipo con los registros de emparejamiento existentes.
