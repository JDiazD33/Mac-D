# Mac D

Mac D permite ver y controlar una Mac desde el iPhone. Actualiza las dos apps para usar el QR de acceso remoto y el gesto de ventanas. El video y el control requieren la [compilación de desarrollo con sesión en vivo](#prueba-en-vivo-durante-el-desarrollo). En Release siguen desactivados mientras se verifica el bloqueo de macOS.

## Qué conexión elegir

- **Tienes la Mac y el iPhone en el mismo Wi‑Fi.** Abre el icono de la Mac y el iPhone en la barra de menús, activa **Misma red** y toca **Buscar Macs** en el iPhone. No necesitas configurar una VPN ni introducir una IP.
- **La Mac se queda en casa y sales con el iPhone.** Usa **Desde otra red**. Funciona con datos móviles o con otro Wi‑Fi que tenga Internet, incluido un punto de acceso compartido. La VPN privada permite que los dos equipos se encuentren. El QR le dice al iPhone dónde está la Mac y el emparejamiento le da permiso para usarla.

## Conectar desde otro Wi‑Fi

Prepara el acceso mientras tengas la Mac a mano.

1. **Conecta ambos equipos a una red privada.** Por ejemplo, instala [Tailscale](https://tailscale.com/docs/how-to/quickstart) en la Mac y el iPhone, inicia sesión con la misma cuenta y activa la VPN en ambos. También sirve WireGuard si permite la comunicación entre los dos equipos.
2. **En la Mac**, abre Mac D en la barra de menús y elige **Desde otra red**. Si aparece una dirección sugerida, comprueba que sea la de tu VPN. Pulsa **Activar acceso** y después **Mostrar QR**.
3. **En el iPhone**, abre Mac D, toca **Desde otra red → Escanear QR** y apunta al código de la Mac. Si ya los emparejaste, espera la comprobación de identidad y toca **Guardar y conectar**. Si es la primera vez, compara los seis dígitos, pulsa **Aprobar** en la Mac si coinciden y toca **Conectar**. En este caso la dirección se guarda con el emparejamiento.
4. **Pruébalo antes de salir.** Cierra la sesión, apaga el Wi‑Fi del iPhone y deja la VPN activa en ambos equipos. Con datos móviles, toca el nombre de la Mac en **Macs guardadas → Conectar**. Así compruebas que la conexión funciona fuera de la red de casa.

Mantén la Mac despierta, desbloqueada, con Internet y Mac D abierta. El acceso remoto funciona con **Misma red** desactivada. Si sales de Mac D en la Mac, tendrás que activar el acceso de nuevo. Solo necesitas actualizar la dirección guardada si cambia.

### Si algo falla

- **No aparece la VPN.** Actívala y pulsa **Volver a buscar**. Mac D solo sugiere una dirección cuando encuentra un único túnel con una dirección clara. Elige **Elegir otra dirección** si hay varias o tu VPN usa otro tipo de interfaz. Busca la [dirección de la Mac en Tailscale](https://tailscale.com/docs/concepts/tailscale-ip-addresses), por ejemplo `100.90.80.70`. La IP del Wi‑Fi doméstico normalmente solo funciona en casa.
- **No tienes cámara.** En la Mac abre **Usar la dirección manualmente**. En el iPhone elige **Introducir dirección manualmente** y escribe la dirección, por ejemplo `100.90.80.70:47653`, o el nombre DNS de la Mac en tu VPN. El puerto TCP predeterminado es `47653`. El primer emparejamiento sí requiere escanear el código y aprobar en la Mac.
- **La conexión falla.** Comprueba que la VPN permita al iPhone llegar al puerto TCP de la Mac. Si la sesión se corta al cambiar de red, vuelve a conectar. Si el video o el control fallan, abre el engranaje de Mac D y revisa Grabación de pantalla y Accesibilidad.
- **La identidad es distinta.** Verifica la dirección antes de volver a emparejar. Mac D usa TLS 1.3 y comprueba la identidad de la Mac. No abras puertos del router a Internet. Para retirar el permiso de un iPhone, usa **Revocar** en la Mac. Olvidar la dirección en el iPhone solo la quita de la lista.

**Verificación del 13 de diciembre de 2026.** Vision leyó los QR de prueba con IPv4 e IPv6. En el simulador iOS 18.6 se probó el flujo con el contenido del QR, identidades temporales y una conexión TLS local. Se verificó el primer emparejamiento con aprobación, volver a guardar una dirección sin repetir el emparejamiento y rechazar otra identidad en la dirección guardada. Queda probar la cámara, el gesto de tres dedos y la sesión a través de una VPN con un iPhone físico.

**Verificación del 6 de diciembre de 2026.** En un simulador iOS 18.6 y una copia de prueba del agente macOS, se comprobó el emparejamiento por IP con Bonjour apagado, la recuperación de la dirección desde el llavero al relanzar el cliente, la apertura de los canales de sesión, la revocación y el cierre del puerto al desactivar el acceso. Otra prueba intercambió datos de control, video y audio a través de un intermediario local IPv4/IPv6 con retardo. La prueba de imagen y sonido en vivo con un iPhone físico en otro Wi‑Fi sigue pendiente.

## Abrir en Xcode

Abre `MacD.xcodeproj` y elige `MacD-iOS` para el cliente o `MacD-macOS` para la app de la barra de menús. Las bases de despliegue provisionales son iOS 18 y macOS 15. Para instalar el cliente en un iPhone físico necesitarás configurar la firma de desarrollo en Xcode.

Desde la carpeta del proyecto, puedes compilar ambos esquemas sin firma para verificar el código.

```sh
xcodebuild -project MacD.xcodeproj -scheme MacD-iOS \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project MacD.xcodeproj -scheme MacD-macOS \
  -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO build
```

### Liberar espacio después de las pruebas

Cuando terminen las compilaciones y las pruebas, ejecuta este bloque desde la raíz del proyecto para borrar las carpetas `.build` de los tres paquetes.

```sh
for paquete in Pairing Pointer Video; do
  swift package --package-path "$paquete" reset
done
```

Swift volverá a crear esas carpetas al compilar o probar cada paquete. La primera compilación después de la limpieza puede tardar más.

## Probar el diseño y el puntero en el simulador

1. Abre `MacD.xcodeproj` en Xcode y selecciona el esquema **MacD-Demo-iOS**.
2. Selecciona un simulador de iPhone con iOS 18.6 o posterior y pulsa **⌘R**.
3. Arrastra en el trackpad para llevar el puntero a la carpeta de prueba. Toca una vez para seleccionarla o dos veces para abrirla.
4. En el menú **···** de la barra, elige **Esperar imagen** o **Interrumpir conexión**. En la pantalla interrumpida, **Volver a conectar** regresa a la espera.

La demo usa una pantalla local de ejemplo y las vistas de Mac D. Se ejecuta en el simulador sin configurar un equipo de firma ni iniciar el agente de la Mac.

## Probar el descubrimiento

1. Ejecuta `MacD-macOS` desde Xcode, abre Mac D en la barra de menús y activa **Misma red**. La Mac anuncia su nombre mientras la visibilidad está activa. El engranaje de **Ajustes** abre los permisos de pantalla y accesibilidad.
2. Ejecuta `MacD-iOS`, abre el cliente y toca **Buscar Macs**. Un anuncio disponible aparece en la lista. Cuando retires el anuncio desde la Mac, su entrada debe desaparecer.

La lista muestra el estado de cada Mac. Si falta acceso a la red local, el iPhone ofrece **Abrir Ajustes**. Al regresar, reintenta la búsqueda si estaba bloqueada por ese permiso. La comprobación de identidad y la conexión también pueden ofrecer **Abrir Ajustes** cuando el sistema deniega el acceso TCP local. [Privacidad de red local en Apple](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)

El simulador permite probar la aparición y retirada de anuncios. Usa un iPhone físico para verificar la alerta del sistema y el comportamiento al conceder o denegar el permiso de red local. [Apple sobre las pruebas de Bonjour](https://developer.apple.com/forums/thread/735862) · [Privacidad de red local](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy)

La prueba con Xcode 27.2 y el simulador iOS 18.6 mostró la lista vacía, el anuncio del agente como **Por emparejar** y su retirada al salir del agente. También compiló el destino de iPhone físico sin firma. Para repetir la prueba automatizada, los productos Debug admiten `--advertise-for-testing` en macOS y `--browse-for-testing` en iOS.

## Probar el emparejamiento

Para esta prueba con Bonjour, usa la misma red local. Para emparejar por dirección, sigue los pasos de [conexión desde otro Wi‑Fi](#conectar-desde-otro-wifi). El simulador cubre el flujo sin cámara. La cámara, el permiso de red local y el llavero con firma de desarrollo se comprueban en un iPhone físico.

**En la Mac**

1. Abre Mac D en la barra de menús y activa **Misma red**.
2. Elige **Emparejar un iPhone**. La ventana muestra un código QR que vale dos minutos y acepta una sola solicitud. Si nadie aprueba en 60 segundos, la solicitud caduca.

**En el iPhone**

1. Abre `MacD-iOS`, toca **Buscar Macs** y toca tu Mac en la lista.
2. Toca **Escanear código** y apunta la cámara al QR de la Mac.
3. Compara los seis dígitos de ambos equipos. Si coinciden, elige **Aprobar** en la Mac. Si no, elige **Rechazar**.

**Cancelar** permanece en la barra del iPhone mientras escaneas o esperas la aprobación. Si el iPhone no puede abrir la cámara, la pantalla muestra el motivo y ofrece **Abrir Ajustes** cuando falta permiso.

Qué verás si algo falla:

- **El código caducó**: pasaron los dos minutos o cerraste la ventana. Genera otro en la Mac.
- **Este código ya se usó**: el mismo QR llegó por segunda vez. Cada código sirve una sola vez.
- **La Mac rechazó la solicitud**: elegiste **Rechazar** en la Mac. No se guarda ningún emparejamiento.
- **La Mac seleccionada no coincide con el código**: la Mac que respondió no presenta la identidad del QR. Puede ser otro equipo con el mismo nombre. Elige tu Mac y vuelve a escanear.

Una Mac ya emparejada aparece como **Por verificar** mientras el iPhone comprueba su identidad, y como **Emparejada** solo si presenta la identidad guardada. Si otro equipo usa el mismo nombre, la fila queda en **Por emparejar**, su ficha dice **Esta Mac no es la que emparejaste** y no se establece la conexión. Si la comprobación no termina, **Volver a comprobar** la repite.

**Pruebas en el simulador**

Las apps Debug aceptan indicadores de prueba. Ninguno aprueba la solicitud: sigue haciendo falta **Aprobar** en la Mac.

- En la Mac, abre la app con `--advertise-for-testing --open-pairing-for-testing`. Anuncia «Mac D QA», abre la ventana de emparejamiento e imprime una línea `MACD_TEST_PAIRING_CODE=…`. Con `--advertise-for-testing` usa una identidad efímera y un almacén en memoria, así que no toca el llavero.
- En el iPhone, abre el cliente con `--browse-for-testing --pair-code-for-testing <código>`. Cuando aparezca la Mac de prueba, el emparejamiento empieza sin cámara. Con `--pair-target-for-testing <nombre>` eliges otra Mac. `--ephemeral-pairing-for-testing` deja la identidad y las Macs emparejadas en memoria, por si el llavero del simulador no está disponible.

El código impreso vale dos minutos y es un secreto: no lo compartas. Añade los indicadores en Xcode, en Product > Scheme > Edit Scheme > Run > Arguments > Arguments Passed On Launch.

**Pruebas del paquete**

Desde la raíz de Mac D, ejecuta:

```sh
swift test --package-path Pairing
```

La prueba `RoutedSessionTests` conecta por dirección sin Bonjour. Un intermediario local pasa los bytes de IPv4 a IPv6 con retardo. La prueba verifica el emparejamiento, el intercambio de datos en los tres canales y la revocación. Para validar tu VPN, repite la prueba con los equipos en redes distintas.

Las pruebas de llavero crean elementos temporales en el llavero de inicio de sesión, con servicios que empiezan por `com.macd.tests.`, y los borran al terminar.

**Resultados del 19 de noviembre de 2026**

- `swift test --package-path Pairing` pasó 181 pruebas en 14 grupos, con TLS 1.3 real en loopback y el llavero de inicio de sesión. Cubren la aprobación con las dos identidades guardadas, el rechazo, el código caducado y el reutilizado, la aprobación fuera de plazo, un equipo con el mismo nombre al emparejar y al comprobar la identidad, y la persistencia en el llavero. No quedaron elementos `com.macd.tests.` en el llavero.
- `MacD-iOS` compiló para simulador, dispositivo y Release, y `MacD-macOS` para Debug y Release, sin avisos del compilador. Los indicadores de prueba no están en los binarios Release.
- En el simulador iPhone 13 con iOS 18.6, frente a la app Debug de la Mac, el iPhone mostró **Confirma en tu Mac** con los seis dígitos. Tras **Aprobar** en la Mac, la lista marcó la Mac como **Emparejada** y **Comprobar identidad** la verificó. El registro siguió en el llavero del simulador al reabrir la app. El mismo código, presentado otra vez, dio **Este código ya se usó**. Otra instancia anunciada como «Mac D QA» con otra identidad se rechazó al emparejar (**La Mac seleccionada no coincide con el código**) y al comprobar la identidad (**Esta Mac no es la que emparejaste**). Con anuncios Bonjour, ese rechazo tardó unos 10 segundos.
- Quedan para el iPhone físico el escáner de la cámara, el aviso de red local y el llavero de protección de datos con la firma de desarrollo. En la Mac firmada falta comprobar si el llavero de inicio de sesión pide permiso al leer la identidad.

## Probar la reconexión y la revocación

Necesitas una Mac ya emparejada con el iPhone, como se describe en la sección anterior.

**En el iPhone**

1. Abre `MacD-iOS` y toca **Buscar Macs**. La Mac emparejada aparece como **Por verificar** y, cuando el iPhone comprueba su identidad, como **Emparejada**.
2. Toca la Mac y después **Conectar**. La sesión se abre sin pedir un código nuevo. Si la Mac cambió de dirección, el iPhone la comprueba de nuevo y **Conectar** funciona igual.

**En la Mac**

1. Abre Mac D en la barra de menús y entra en **Ajustes** con el engranaje. En «iPhones emparejados», elige **Revocar…** junto al iPhone. La fila te pide confirmar que tendrá que emparejarse de nuevo. Elige **Revocar** o **Cancelar**.
2. Al confirmar, la Mac cierra la conexión de ese iPhone. El iPhone muestra que la Mac revocó su acceso y que hay que emparejarla de nuevo con un código nuevo.

Dos Macs con el mismo nombre mantienen registros separados. Cada fila se marca como **Emparejada** solo si la identidad que responde en su dirección está guardada.

Las pruebas del paquete cubren estos casos: la reconexión tras un cambio de dirección, dos Macs con el mismo nombre, la revocación de una sesión abierta y una apertura de canal que coincide con una revocación. Se ejecutan con `swift test --package-path Pairing`. La comprobación en iPhone físico sigue pendiente.

**Resultados del 20 de noviembre de 2026**

El núcleo de 2.4 está integrado en este proyecto. Las pruebas con TLS local verificaron la reconexión con una dirección distinta, la revocación durante una apertura y la necesidad de un emparejamiento nuevo después de revocar. Con video en cola, la Mac descarta las escrituras pendientes y el iPhone de prueba detecta el cierre en el canal de control. También se verificó la negociación que asocia video y control con la misma sesión.

En la revisión final, `swift test --package-path Pairing` pasó 250 pruebas en 21 grupos sin dejar elementos `com.macd.tests.` en el llavero. Entre ellas están dos Macs con el mismo nombre, la misma Mac en otro puerto y en IPv6 con un certificado nuevo, la revocación con un canal abierto y la revocación que llega antes de comprobar al iPhone, entre el registro y la respuesta, durante la respuesta y justo después de entregar el canal. `MacD-iOS` (simulador y dispositivo) y `MacD-macOS` compilaron sin avisos del compilador. En el simulador iPhone 13, una Mac de prueba anunciada como «Mac D QA» con otra identidad apareció como **Por verificar** y, tras la comprobación, como «Identidad distinta», sin el sello **Emparejada**. La revocación desde la interfaz de la Mac y la reconexión tras un cambio real de dirección quedan para la prueba con el iPhone físico.

## Primer prototipo

El hito cubre el descubrimiento de la Mac desde un iPhone físico, el emparejamiento con aprobación local, la vista en vivo y el control de Finder. La Mac puede cerrar la sesión y revocar el acceso.

### Prueba en vivo durante el desarrollo

Para una prueba supervisada con un iPhone físico, ejecuta **MacD-macOS** en **Debug**. El esquema compartido ya incluye `--enable-live-session-for-testing`. En Xcode encontrarás los argumentos en **Product → Scheme → Edit Scheme → Run → Arguments**. Activa **Misma red** o configura **Desde otra red**, concede Grabación de pantalla y, si quieres controlar el puntero, Accesibilidad. Desde `MacD-iOS`, elige una Mac emparejada y toca **Conectar**.

El visor espera el primer cuadro del canal autenticado. En la Mac, el panel indica qué iPhone está conectado y permite desconectarlo. En el iPhone, el control se habilita después de presentar el primer cuadro y recibir el estado de Accesibilidad. La captura real requiere esa opción de Debug mientras se verifica el bloqueo de macOS con la pantalla despierta. Para la prueba local del diseño y los gestos usa **MacD-Demo-iOS**.

### Ventanas de la app

Abre dos ventanas de Finder y deja Finder al frente en la Mac. Durante una sesión en vivo, elige **Trackpad** en el iPhone y desliza tres dedos hacia abajo sobre la superficie del trackpad. También puedes tocar **⌘ → Ventanas de la app** en cualquiera de los dos modos. Ambas acciones envían **Control + ↓** a la Mac. Elige la ventana que quieras o repite el gesto para salir.

Si no se abre la vista, prueba **Control + ↓** en el teclado de la Mac. Comprueba el atajo de ventanas de la aplicación en los ajustes de teclado de Mission Control si lo cambiaste o desactivaste. [Guía de Mission Control de Apple](https://support.apple.com/es-es/guide/mac-help/mh35798/27/mac/27)

### Pruebas en el iPhone XR

El XR de pruebas tiene iOS 18.7.12 y modo de desarrollador activado. En Xcode, elige el equipo de desarrollo de `com.macd.client` en **Signing & Capabilities** y ejecuta `MacD-iOS` con el XR como destino. Añade `--session-diagnostics` a ambos esquemas Debug si vas a medir la sesión. Conserva cada par de registros antes de repetir una prueba, porque se reemplazan al cerrar la sesión. [Cómo extraer y comparar los registros](Video/README.md#verificación)

1. **Descubrimiento y permisos.** Con ambos equipos en el mismo Wi‑Fi, toca **Buscar Macs** mientras el agente está oculto. Haz visible la Mac y comprueba que aparezca. Compara la lista vacía con el aviso al desactivar **Red local** para Mac D en los ajustes del iPhone. Vuelve a conceder el permiso y regresa a la app para verificar que reanude la búsqueda.
2. **Video y control.** Conéctate a la Mac emparejada o escanea el QR y aprueba la solicitud si es la primera conexión. Comprueba que la vista pasa de espera a imagen en vivo y que el panel identifica al iPhone. En Finder, abre una carpeta de prueba con doble toque en **Trackpad**. Cambia a **Toque directo** y prueba el centro y las esquinas de la imagen. Comprueba que las franjas y los controles locales dejen quieto el puntero. Repite en vertical y en ambos giros horizontales.
3. **Teclado.** Abre un documento nuevo en TextEdit. En el iPhone, toca **Abrir teclado** y escribe `Mañana, café ☕`: cada letra debe aparecer en TextEdit al momento. Prueba **intro**, mantén pulsado **Borrar** y, en la barra sobre el teclado, **esc**, **tab** y las flechas. Toca **⌘** y luego **a**, **c** y **v** para comprobar los atajos, y verifica que ninguna tecla modificadora quede pulsada.
4. **Audio del sistema.** En una sesión nueva, comprueba que el botón muestre **Audio**. Reproduce en la Mac un video con un destello y un sonido simultáneos y toca **Audio**. Escucha el XR y comprueba la coincidencia al principio y después de un minuto. Toca **Silenciar** y comprueba que el sonido cese mientras Finder sigue respondiendo. Si se interrumpe solo el audio, verifica que el visor y el control sigan activos y vuelve a tocar **Audio no disponible**. En los dos pasos siguientes, activa el audio antes de interrumpir la sesión y comprueba que al reconectar empieza apagado.
5. **Desconectar y salir.** Desde el icono de Mac D en la barra de menús, elige **Desconectar iPhone**. El XR debe retirar la imagen, detener el audio y deshabilitar el control. Conéctate de nuevo y elige **Salir de Mac D** en ese mismo panel. El icono debe desaparecer y la sesión debe cerrarse en el XR. Vuelve a abrir la app, haz visible la Mac y comprueba que puedes conectar con el emparejamiento guardado.
6. **Interrupciones y permisos.** Corta el Wi‑Fi del XR y, al recuperarlo, prueba **Volver a conectar**. Bloquea la Mac durante una sesión y comprueba que el XR pierda imagen, audio y control. Prueba una sesión sin Accesibilidad y verifica que muestre imagen con el control deshabilitado. Si retiras el permiso de captura durante una sesión y el agente sigue abierto, espera el aviso **La Mac necesita permiso para compartir su pantalla**. Deja la revocación del emparejamiento para el final, porque exige volver a emparejar.

Para medir, repite el mismo movimiento de una ventana de Finder con red normal, una pérdida breve y un corte con reconexión. Anota el tiempo entre **Conectar** y la primera imagen y, con una grabación que muestre el toque y el visor, el tiempo entre el doble toque y el cambio visible en Finder. Guarda los registros de cada intento junto con el resultado observado.

- [Propuesta del prototipo](openspec/changes/add-local-mac-control/proposal.md)
- [Diseño técnico](openspec/changes/add-local-mac-control/design.md)
- [Tareas y verificaciones pendientes](openspec/changes/add-local-mac-control/tasks.md)
- [Análisis de Duplicación del iPhone con REA](REA-Duplicacion-del-iPhone.md)

El flujo OpenSpec está configurado para Codex en este proyecto. Con Node.js 22.20 o posterior puedes consultar y validar el cambio con la versión fijada.

```sh
npx --yes @fission-ai/openspec@2.1.0 status --change add-local-mac-control
npx --yes @fission-ai/openspec@2.1.0 validate add-local-mac-control --strict
```

## Estado de la verificación física

Xcode reconoció el XR con iOS 18.7.12 y abrió la compilación de desarrollo que ya estaba instalada. Las comprobaciones de cámara, llavero, permisos, Finder, TextEdit y reconexión se siguen en el [prototipo](openspec/changes/add-local-mac-control/tasks.md) y en las [mejoras de sesión](openspec/changes/improve-local-session/tasks.md).

El servicio Bonjour `_macd._tcp` es una pista de descubrimiento. El emparejamiento con aprobación local, la verificación de identidades en TLS, la reconexión y la revocación están implementados en las tareas 2.3 y 2.4. El código enlaza la captura y el control con dos canales autorizados de una sesión. Quedan la prueba en iPhone físico y los casos de interrupción descritos en el [diseño técnico](openspec/changes/add-local-mac-control/design.md).

El ejemplo de Apple para iPadOS y visionOS sirve como referencia para las identidades y la verificación TLS. Usa las APIs de red de iOS 26. La implementación de Mac D debe mantener la base provisional de iOS 18. [Identidad para TLS local](https://developer.apple.com/documentation/network/creating-an-identity-for-local-network-tls) · [Ejemplo de Apple](https://developer.apple.com/documentation/visionos/connecting-ipados-and-visionos-apps-over-the-local-network)
