# Proposal

## Why

Queremos resolver tareas cortas en nuestra Mac desde el iPhone. Una sesión local que permita abrir una carpeta con el puntero del teléfono probará si el acceso y el control se sienten cómodos en una pantalla pequeña.

## What Changes

- Dos apps SwiftUI compilables con Xcode. El iPhone inicia la sesión y la Mac la administra desde su barra de menús.
- Descubrimiento automático en la red local, aprobación inicial en la Mac y reconexión de dispositivos autorizados.
- Vista en vivo de la pantalla principal de una Mac despierta, con trackpad táctil y clic principal desde el iPhone.
- Indicador de sesión en la Mac, con acciones para desconectar y revocar el acceso.

El primer hito cubre una Mac, un iPhone y una sesión en la misma red. Teclado, audio, varios monitores y acceso por internet pertenecen a hitos posteriores.

## Capabilities

### New Capabilities

- `local-pairing` — descubrimiento y autorización de dispositivos en la red local.
- `screen-streaming` — inicio, presentación y finalización de la vista en vivo.
- `remote-pointer` — movimiento y clic principal dentro de una sesión autorizada.

### Modified Capabilities

## Impact

Dos destinos de Xcode y permisos del sistema en ambas plataformas. Las pruebas de firma, red local, captura y control requieren una Mac y un iPhone físicos.
