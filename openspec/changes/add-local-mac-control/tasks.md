# Tasks

## 1. Base nativa

- [x] 1.1 Crear los destinos SwiftUI de iPhone y macOS y verificar ambos esquemas con `xcodebuild`.
- [ ] 1.2 Comprobar en un iPhone físico la firma de desarrollo y el permiso de red local. En la Mac, comprobar captura de una pantalla y publicación de un clic con sus respectivos permisos.
- [x] 1.3 Mostrar en la barra de menús el estado de los permisos de pantalla y accesibilidad. Verificar que el panel los consulta mediante las APIs de comprobación, sin solicitar acceso.

Xcode abrió en el XR con iOS 18.7.12 la compilación de desarrollo instalada. La verificación física de red local, captura y clic sigue la [secuencia del README](../../../README.md#pruebas-en-el-iphone-xr).

## 2. Descubrimiento y confianza

- [x] 2.1 Implementar el anuncio voluntario de la Mac y listar servicios en el cliente. Verificar en el simulador que aparece el anuncio y se retira cuando deja de publicarse.
- [ ] 2.2 Probar el descubrimiento con un iPhone físico y verificar que el cliente distingue un permiso de red denegado de una lista vacía.
- [x] 2.3 Implementar el emparejamiento aprobado en la Mac y la persistencia de identidades. Verificar que una solicitud rechazada o vencida y un equipo que suplante el nombre se rechazan.
- [x] 2.4 Reutilizar la identidad al cambiar de IP y añadir revocación. Verificar que una identidad revocada necesita emparejarse de nuevo.

La tarea 2.3 se verificó con las pruebas del [paquete de emparejamiento](../../../Pairing/README.md) y en el simulador. Las pruebas TLS locales de 2.4 verifican la reconexión con otra dirección, los registros separados para dos Macs con el mismo nombre, el cierre de los canales al revocar y las aperturas que coinciden con una revocación. En el simulador, una Mac con un nombre emparejado se muestra como «Por verificar» y pierde el sello si responde otra identidad. Quedan para el iPhone físico el escáner de la cámara, el aviso de red local y el llavero con la firma de desarrollo.

Para 2.2, el iPhone distingue una lista vacía de un permiso de red local denegado y reintenta Bonjour al volver de Ajustes. Las pruebas del paquete también comprueban el error de permiso cuando una conexión TCP queda esperando por esa causa. La comprobación del aviso y del permiso del sistema queda para el iPhone físico.

## 3. Imagen en vivo

- [ ] 3.1 Implementar el canal cifrado de video para una pantalla con H.264. Verificar en el iPhone que una ventana de Finder se actualiza visiblemente y que una sesión sin permiso de captura no recibe imagen.
- [ ] 3.2 Mostrar espera, primer cuadro e interrupción e identificar el iPhone conectado en la barra de menús. Verificar que el indicador cambia al presentar el primer cuadro, que se puede desconectar desde la Mac y que el teléfono retira la imagen al detectar un cierre.

Para la tarea 3.1 las apps ya vinculan la sesión autenticada con la captura y el [visor de video](../../../Video/README.md). Las pruebas locales cubren la negociación TLS y los estados de permisos. La captura real está disponible como prueba explícita en Debug. Queda comprobar en hardware que Finder se actualiza y que la falta de permiso impide enviar imagen.

En 3.2 la vista del iPhone y el panel de la Mac ya usan la sesión cifrada. El visor retira la imagen si se cierra cualquiera de los canales. El panel identifica al iPhone autorizado y permite desconectarlo mediante el UUID vigente. Queda verificar en hardware el acuse de presentación de Metal y la retirada de la imagen al cerrar.

Al interrumpirse el video, el iPhone retira la imagen y descarta la entrada pendiente. El canal de control tiene hasta tres segundos para entregar el motivo de la Mac, por ejemplo la pérdida del permiso de captura. Si el canal de control se cierra antes, el iPhone termina la sesión de inmediato. Una prueba en el simulador con canales TLS locales verificó el aviso tardío y el vencimiento del plazo. La prueba simuló la confirmación de Metal.

## 4. Control del puntero

- [ ] 4.1 Implementar el canal cifrado de control y vincularlo al par autenticado. Verificar que el agente descarta entradas previas a la confirmación del primer cuadro y que después un doble clic abre una carpeta en Finder.
- [ ] 4.2 Verificar en la Mac que la falta de permiso de control, la revocación o el cierre impiden publicar eventos posteriores y dejan el botón liberado.

El [paquete de control](../../../Pointer/README.md) está conectado al canal cifrado. El iPhone habilita el trackpad tras enviar el acuse del primer cuadro presentado y recibir permiso de control de la Mac. Las pruebas del paquete usan un publicador simulado. Queda comprobar en hardware el doble clic en Finder y el cierre ante una revocación o un bloqueo.

## 5. Demo física

- [ ] 5.1 Ejecutar desde cero el flujo de descubrir, aprobar, mostrar la pantalla y abrir una carpeta en el iPhone. Registrar tiempos hasta la primera imagen y del clic al cambio visible.
- [ ] 5.2 Probar un corte de Wi-Fi y la reconexión. Verificar el cierre al bloquear la Mac, revocar el iPhone o perder el permiso de captura durante una sesión. Documentar los resultados y las limitaciones observadas.
