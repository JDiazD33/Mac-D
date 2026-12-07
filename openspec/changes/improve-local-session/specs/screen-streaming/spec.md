# Recuperación de la vista en vivo

## ADDED Requirements

### Requirement: Recuperación tras una pausa de video
El cliente SHALL distinguir una pantalla estática de un retraso confirmado de video. Durante el retraso SHALL indicar el estado de la imagen y suspender la entrada hasta presentar un cuadro vigente.

#### Scenario: La pantalla de la Mac está quieta
- **WHEN** el contenido permanece quieto y la sesión confirma que la captura sigue disponible
- **THEN** el iPhone mantiene el estado en vivo y el control disponible

#### Scenario: El video se retrasa con la sesión activa
- **WHEN** la pantalla de origen se actualiza, la imagen del iPhone queda atrasada y los canales siguen abiertos
- **THEN** el iPhone informa del retraso, suspende la entrada mientras la imagen esté atrasada y retoma el control al presentar la imagen vigente

### Requirement: Reconexión tras una interrupción de red
Al recuperar la red, el cliente SHALL ofrecer reconectar con la identidad emparejada mediante una sesión nueva. Cada sesión SHALL descartar la entrada pendiente de sesiones terminadas.

#### Scenario: Se corta y vuelve el Wi-Fi
- **WHEN** el usuario recupera la red y toca «Volver a conectar»
- **THEN** aparece un cuadro de una sesión nueva con la misma Mac autorizada y el control se habilita tras presentarlo

### Requirement: Evidencia para diagnosticar una sesión
El prototipo SHALL registrar localmente los tiempos de captura, envío, recepción y presentación y la primera causa conocida de cierre. Los registros SHALL contener solo metadatos técnicos de la sesión.

#### Scenario: Se comparan una sesión normal y una con pérdida
- **WHEN** se repite el mismo movimiento de Finder en condiciones normales y con un corte de red controlado
- **THEN** los registros permiten medir pausas con la captura activa y distinguir un cierre iniciado por la app, la captura o el transporte
