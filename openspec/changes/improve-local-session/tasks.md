# Tasks

## 1. Estabilidad en red local

- [ ] 1.1 Instrumentar la captura, el envío, la recepción, la presentación y la causa de cierre. Verificar que una sesión del XR genera metadatos correlacionables por cuadro y canal usando un movimiento reproducible en Finder.
- [ ] 1.2 Medir el primer cuadro, el retraso de presentación y las pausas con red normal, una pérdida breve y un corte con reconexión, como parte de la prueba física 5.2 del prototipo. Registrar los resultados y distinguir retransmisión, retraso de video y cierre de sesión.
- [ ] 1.3 Ajustar la etapa que acumule retraso y manejar el estado de imagen atrasada. Repetir la misma prueba física y comparar las pausas y el tiempo de recuperación. Validar que la pantalla estática siga disponible y que al reconectar se descarte la entrada de la sesión terminada.

El diagnóstico conserva en cada equipo los eventos recientes y la causa de cierre de la última sesión. La escritura y el reemplazo de ese registro se verificaron con pruebas. El [informe de sesión](../../../Video/README.md#verificación) se comprobó con registros sintéticos de pausas, imagen estática y sesiones diferentes. Con una escritura de control bloqueada, las pruebas del emisor verifican que los movimientos relativos adicionales se descartan al llenarse la cola y que los clics aceptados conservan su orden en ambos formatos. Queda medir el comportamiento de la sesión en el XR durante un corte real.

El registro conserva el tiempo hasta la primera imagen aunque el inicio salga del búfer de eventos recientes. El informe correlaciona cuadros de ambos equipos y desglosa el tiempo de las etapas para preparar la medición física. También mide el tiempo desde el último cuadro nuevo hasta el cierre y señala los intervalos que los registros no permiten comparar.

## 2. Toque directo y teclado

- [x] 2.1 Negociar el formato de control ampliado entre identidades emparejadas. Probar las cuatro combinaciones de versiones, el rechazo de mensajes inválidos y la vigencia de la revocación y los permisos.
- [ ] 2.2 Implementar posición y clic directos en una acción y conservar el modo Trackpad. Probar las esquinas de la imagen, los márgenes y los controles locales en vertical y en ambos giros horizontales. Comprobar en el XR que un toque produce el clic en el punto esperado de Finder.
- [ ] 2.3 Integrar el teclado de iOS y las acciones básicas de tecla en macOS. Verificar en TextEdit un texto con ñ, tildes y emoji, junto con Retorno, Borrar y flechas. Probar que un cierre o una revocación descarta las acciones pendientes.

La negociación, el toque directo, el teclado y el diagnóstico ya estaban integrados en las compilaciones Debug de la Mac y el XR. Las pruebas cubren formato anterior, formato ampliado, retorno al formato anterior, entradas inválidas y permisos del control. La validación física de Finder, TextEdit y las pausas del Wi‑Fi queda pendiente.

El cliente de iOS comprueba si el teclado sigue componiendo texto antes de enviarlo. Las pruebas de macOS comprueban el UTF‑16 y las pulsaciones y liberaciones que prepara Core Graphics para Retorno, Borrar y las flechas. La [secuencia del XR](../../../README.md#pruebas-en-el-iphone-xr) verifica su efecto en TextEdit.

## 3. Audio del sistema

- [ ] 3.1 Capturar la salida de la Mac y negociar un canal cifrado opcional que comparta la sesión y se active con «Audio». Verificar silencio al inicio y cierre del canal al silenciar, bloquear, revocar o perder el permiso de captura.
- [ ] 3.2 Reproducir audio en el XR con colas acotadas y sincronía con el video. Comprobar con un video de referencia la sincronía y verificar que una falla de audio permite continuar con la imagen y el control.

La captura y el canal opcional de 3.1 están integrados en ambos destinos. Las pruebas con TLS local e identidades efímeras comprueban el inicio con dos canales, la activación, el silencio, la reactivación, la revocación y el rechazo de otra identidad, de una respuesta repetida y de un secreto ajeno. Tras cerrar solo audio, video y control siguen transmitiendo. Las pruebas con PCM sintético comprueban la trama, la marca de presentación y el descarte de muestras atrasadas cuando se llena la cola.

Queda verificar con el XR la captura real al reproducir sonido en la Mac y el cierre al silenciar, bloquear o retirar el permiso. El botón pasa de **Conectando audio** a **Silenciar** al programar la primera muestra en la salida del iPhone.

En 3.2, las pruebas con renderizado manual de AVAudioEngine verificaron las muestras de ambos canales para PCM planar e intercalado, los límites de la cola, el vaciado al silenciar y el rechazo de trabajo posterior sobre un reproductor cerrado. Se comprobó el cálculo de espera inicial con PTS y una pantalla estática. Queda escuchar el XR y medir el desfase al comienzo y durante un video de referencia. También queda confirmar en el dispositivo que una interrupción exclusiva de audio deja operativos Finder y el visor.
