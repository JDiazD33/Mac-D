# Qué podemos aprender de Duplicación del iPhone

19 de noviembre de 2026

El hallazgo más útil para nuestra app es que Duplicación del iPhone representa por separado el dispositivo, la sesión, la imagen y el control. Además, el framework de Apple define marcas distintas para el comienzo de la sesión, el primer cuadro y el recorrido de un evento de entrada. Podemos trasladar esas decisiones a un agente para Mac y un cliente para iPhone construidos con APIs públicas.

## Qué encontré en la Mac

Analicé con REA 6.7.0 la app instalada en `/System/Applications/iPhone Mirroring.app`. Es `com.apple.ScreenContinuity`, versión 1.6, compilación 98.5, en macOS 26.6.2 (25G83). El ejecutable contiene slices `arm64e` y `x86_64`. La inspección de símbolos se hizo sobre `arm64e`. `codesign` validó la firma en disco.

| Hallazgo | Evidencia y alcance | Qué haría en nuestra app |
| --- | --- | --- |
| La app visible delega parte de su lógica al sistema | El ejecutable enlaza con SwiftUI y AppKit, además de `ScreenContinuityUI`, `ScreenContinuityServices` y `ScreenSharingKit`. Importa `MainScene` y `MainSceneModel` desde el primer framework. La firma contiene capacidades privadas de Apple. | Hacer que el agente de la Mac sea responsable de los permisos y la sesión. Usar SwiftUI en el iPhone para mostrar el estado, la imagen y los controles. |
| Un dispositivo detectado puede estar en varios estados | `ContinuityDevice` expone identidad, compatibilidad, emparejamiento, bloqueo y geometría opcional. Los imports también incluyen una publicación de cambios de dispositivo. | Mostrar por separado una Mac encontrada, su estado de emparejamiento y su disponibilidad. Usar un identificador persistente para reconocerla cuando cambie su IP. |
| Imagen y control tienen interfaces distintas | `MediaTransportClientSessionProviding` expone operaciones diferentes para crear un stream multimedia y un stream de mensajes de control. `ControlTransport` declara modos de entrega y una opción fiable. Esto describe interfaces lógicas. | Mantener el flujo de video y los eventos de entrada independientes. Entregar clics y pulsaciones de teclado de forma fiable. Para el movimiento del puntero, acumular deltas durante intervalos cortos sin enviar una cola de movimientos viejos. |
| La geometría de la pantalla forma parte del modelo | La firma de `ContinuityDevice` incluye tamaño y escala. Apple también documenta el cambio de orientación durante una sesión. | Enviar las dimensiones y la escala de la pantalla al conectar. Calcular los clics sobre el área real del video, teniendo en cuenta las bandas, el zoom y la orientación del iPhone. |
| La latencia se puede medir por etapas | `SSKSignposts.plist` declara `SSKSessionStartup`, `SSKSessionRunning` y `SSKFirstFrame`, además de marcas de recepción, envío y entrega de eventos de entrada. Son definiciones de instrumentación. | Medir desde el toque en **Conectar** hasta la primera imagen visible, y desde el toque de control hasta el cambio visible en el iPhone. Registrar los tramos internos con `OSSignposter`. |
| Los bloqueos tienen una explicación concreta | Los recursos de `ScreenSharingKit` distinguen problemas de conexión, disponibilidad, bloqueo y autenticación. La guía de Apple documenta pausa por inactividad, finalización al desbloquear el iPhone y revocación del acceso. | Dar un estado y una acción concreta para cada fallo. Si la Mac se bloquea, terminar la sesión de la primera versión y mostrar el motivo. Si cae la red, intentar recuperar la sesión solo mientras el dispositivo siga autorizado. |

[Guía de Duplicación del iPhone de Apple](https://support.apple.com/en-us/120421) · [Medición con OSSignposter](https://developer.apple.com/documentation/os/recording-performance-data)

## Cómo lo aplicaría al primer prototipo

1. **Descubrir y autorizar.** El agente se anuncia por Bonjour. El primer emparejamiento exige aprobación local en la Mac, por ejemplo mediante un QR de un solo uso que identifique al agente. Guardamos las identidades en el llavero y las verificamos en las conexiones cifradas posteriores. La Mac muestra quién está conectado y permite desconectar o revocar el acceso. [Privacidad de red local](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy) · [Network framework](https://developer.apple.com/documentation/network)
2. **Presentar una imagen reciente.** Capturar una pantalla con `ScreenCaptureKit`, codificar H.264 en tiempo real con `VideoToolbox` y mostrar el video en el iPhone. Probaría primero dos conexiones TLS, una para video y otra para control, vinculadas a la misma sesión autenticada. Mantendría acotada la cola antes de codificar y pediría un cuadro clave al restablecer el video. [Captura en macOS](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos) · [Codificación de baja latencia](https://developer.apple.com/documentation/videotoolbox/encoding-video-for-low-latency-conferencing)
3. **Habilitar el control cuando esté listo.** Tras autenticar y recibir la primera imagen, habilitar el trackpad, el toque y el teclado. El agente aplica los eventos con `CGEvent`, con permiso del usuario. Al perder la sesión, libera las teclas y botones retenidos e invalida los eventos de esa sesión. Probaría primero Spotlight, escritura y clic en Finder con el iPhone en vertical. [Permiso para publicar eventos](https://developer.apple.com/documentation/coregraphics/cgrequestposteventaccess%28%29)
4. **Probar las interrupciones desde el principio.** Con una Mac despierta y un iPhone real en la misma red, repetir la conexión inicial y la reconexión con el dispositivo emparejado. Medir los dos intervalos. Luego cortar el Wi-Fi brevemente, bloquear la Mac y revocar el iPhone desde la barra de menús. Verificar en cada caso qué ocurre con la imagen y cuándo el agente deja de aceptar acciones.

La decisión técnica que probaría primero es si dos conexiones TLS bastan para que el puntero y el teclado se sientan inmediatos mientras se actualiza la imagen. Si el video se atrasa con pérdida o congestión, podemos comparar alternativas de transporte con la misma prueba. El objetivo de producto es abrir un archivo de la Mac con una mano desde el iPhone, con texto legible y sin perder el cursor al hacer zoom.

## Evidencia y alcance

El análisis fue estático. El binario y los recursos verifican dependencias, interfaces y nombres de eventos. Quedaron por determinar el códec efectivo, el protocolo en el aire, la relación entre streams y conexiones físicas, los parámetros negociados y las latencias reales. La documentación de Apple aporta el flujo visible. Las decisiones para el prototipo son propuestas derivadas de esa evidencia.

SHA-256 del ejecutable universal `f358dd7315c53e36dabb8fd343db86a09b879a7845c078d02440744dbc8b0815`.

| Operación | Evidencia de REA |
| --- | --- |
| Inventario del paquete | `ev_a4354b60c2de12824acfc80d6441a8ba6bd3bb5ab82642fe894b54148921e648` |
| Mach-O y dependencias | `ev_23bef4c939880095bf921d6c5958b65edc48a816f5867418de5b66681fdfac82` |
| Firma y capacidades | `ev_cc86c901d8628efb39d752cf2779f602707c021ec42e62bc80781324c38332b2` |
| 46 símbolos de Swift seleccionados | `ev_8954ddaabd01dd4cb0cbf918dd5d8272e956aeb649112dae99aec77a07d14837` |
| `SSKSignposts.plist` | `ev_6bb4179a66b978a88aa6dedef030ab71fa29f6a848037a0f096cf9c1fbeed881` |
| `Localizable.loctable` | `ev_e0f93a1c9c905f0be712da2fe54d466264db961a85c3a7004caa916d8577f7a9` |
