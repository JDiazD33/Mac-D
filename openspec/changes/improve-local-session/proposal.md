# Proposal

## Why

En el iPhone XR ya se puede ver y controlar la Mac, pero la imagen se pausa en algunas conexiones y un cierre de canal puede terminar toda la sesión. Una sesión estable también debe permitir tocar directamente lo que se ve, escribir y oír el audio de la Mac.

## What Changes

- Medir el origen de las pausas y cierres en la red local y reducir el retraso al recuperarse de un pico de tráfico. Mantener el emparejamiento al reconectar.
- Añadir un modo de toque directo sobre la imagen junto con el trackpad relativo. Un toque coloca el puntero y hace clic en ese punto.
- Abrir el teclado nativo del iPhone desde la sesión y enviar texto confirmado y teclas básicas a la Mac autorizada.
- Añadir un control de audio para escuchar en el iPhone lo que reproduce la Mac. El micrófono queda como decisión posterior sobre el dispositivo de origen y la dirección de la voz.

## Capabilities

### New Capabilities

- `remote-keyboard` — escritura y teclas básicas durante una sesión autorizada.
- `system-audio` — reproducción en el iPhone del audio del sistema de la Mac.

### Modified Capabilities

- `screen-streaming` — diagnóstico de pausas, recuperación de la vista en vivo y reconexión.
- `remote-pointer` — posición y clic directos en la imagen con control autorizado.

## Impact

El cliente iOS amplía el visor y los gestos. El agente macOS y los paquetes `Pairing`, `Pointer` y `Video` comparten la negociación de capacidades, el control y la captura. El trabajo parte del prototipo `add-local-mac-control`. La prueba de corte y reconexión del prototipo aporta la medición inicial en el XR.
