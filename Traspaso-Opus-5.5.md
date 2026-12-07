# Mac D · Emparejamiento autenticado

Trabaja en el entorno local **Mac D**. Confirma que la carpeta abierta contiene `MacD.xcodeproj` y el cambio activo `openspec/changes/add-local-mac-control/`. Lee el README, el diseño, las especificaciones y las tareas de ese cambio antes de editar.

## Primera tarea

Implementa la **2.3** de OpenSpec. Una Mac descubierta por Bonjour debe poder emparejarse con un iPhone mediante aprobación explícita en la Mac y con identidad verificable en ambos extremos.

- Conserva el descubrimiento voluntario por `_macd._tcp`. Usa el nombre de Bonjour para mostrar el dispositivo. La identidad de confianza se verifica durante el emparejamiento.
- Adapta el diseño de QR de un solo uso con vigencia limitada y verificación de la identidad de la Mac sobre TLS. Persiste las identidades emparejadas mediante el llavero y conserva la capacidad de revocarlas en la tarea 2.4.
- Usa APIs públicas, con los mínimos de iOS 18 y macOS 15 del proyecto. Mantén los cambios dentro de la carpeta de Mac D y compila con la configuración local. El video y los eventos de entrada pertenecen a sus tareas posteriores.

## Criterios de aceptación

- Una solicitud vigente aprobada localmente registra la identidad de ambos dispositivos. Una solicitud rechazada, caducada o reutilizada se rechaza.
- Si otro anuncio usa el mismo nombre, el iPhone exige que la identidad TLS coincida con la autorizada.
- Compilan `MacD-iOS` y `MacD-macOS`. Documenta las pruebas que ejecutaste, las que requieren un iPhone físico y cualquier decisión que cambie el diseño.
- Valida el cambio con `npx --yes @fission-ai/openspec@2.1.0 validate add-local-mac-control --strict`. Marca únicamente las tareas cuyos criterios hayas verificado. Las tareas 1.2 y 2.2 requieren las comprobaciones en un iPhone físico.

## Referencia para el hito de control

Queremos que el iPhone funcione como un trackpad táctil y que el punto del clic sea visible sobre la imagen. La propuesta para el primer prototipo es mostrar el cursor real de macOS mediante `SCStreamConfiguration.showsCursor`. Después podemos probar un aro blanco translúcido con un centro preciso, usando la posición confirmada por la Mac y ajustándola al tamaño visible del video.
