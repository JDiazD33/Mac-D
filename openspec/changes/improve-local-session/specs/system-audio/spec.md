# Audio del sistema

## Purpose

Permitir escuchar en el iPhone el audio que reproduce la Mac durante una sesión local autorizada.

## ADDED Requirements

### Requirement: Audio del sistema bajo demanda
La Mac SHALL enviar su audio del sistema por la sesión cifrada vigente solo mientras el usuario active «Audio» en el iPhone y la captura esté permitida. El control de audio SHALL empezar desactivado en cada sesión.

#### Scenario: Reproducir un video en la Mac
- **WHEN** el usuario activa «Audio» en la sesión y reproduce un video audible en la Mac
- **THEN** escucha el audio del video en el iPhone y los dos medios avanzan sincronizados

#### Scenario: Silenciar o cerrar la sesión
- **WHEN** el usuario desactiva «Audio» o termina la sesión por cierre, bloqueo, revocación o pérdida de permiso
- **THEN** se detiene el envío y la reproducción descarta el audio que quedaba en cola

### Requirement: Continuidad cuando falla el audio
Una falla limitada al audio SHALL dejar operativos el video y el control de la sesión vigente.

#### Scenario: El audio deja de estar disponible
- **WHEN** el host o el iPhone detecta un fallo de audio mientras el resto de la sesión sigue sano
- **THEN** el iPhone indica el estado del audio y permite seguir usando la imagen y el control
