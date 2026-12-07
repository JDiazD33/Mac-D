# Control del puntero

## Purpose

Permitir que el usuario mueva el puntero de la Mac y realice un clic principal desde el iPhone mientras ve la pantalla.

## ADDED Requirements

### Requirement: Movimiento y clic principal
El cliente SHALL ofrecer una superficie táctil para mover el puntero y realizar clic principal simple o doble. El agente SHALL aplicar los eventos únicamente con permiso de control, desde la sesión autorizada y una vez que el iPhone haya presentado el primer cuadro.

#### Scenario: Abrir una carpeta desde el iPhone
- **WHEN** la sesión está lista y el usuario mueve el puntero y hace doble clic mediante el trackpad táctil
- **THEN** la Mac abre la carpeta seleccionada y el cambio se ve en el iPhone

#### Scenario: Faltan permisos de control
- **WHEN** la Mac puede capturar la pantalla pero carece de permiso para publicar eventos
- **THEN** la imagen sigue disponible, el control permanece deshabilitado y se indica qué permiso falta

### Requirement: Eventos de una sesión cerrada
El agente SHALL descartar la entrada asociada a una sesión cerrada y liberar el estado de entrada que quede retenido.

#### Scenario: Llega un clic atrasado después de desconectar
- **WHEN** el agente recibe un evento de una sesión terminada, bloqueada o revocada
- **THEN** el evento no se publica en macOS
