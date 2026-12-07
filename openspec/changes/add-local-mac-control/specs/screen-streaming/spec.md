# Vista en vivo

## Purpose

Mostrar la pantalla principal de una Mac autorizada y comunicar cuándo la imagen se encuentra en vivo, esperando o interrumpida.

## ADDED Requirements

### Requirement: Acceso a la pantalla
El agente SHALL transmitir una pantalla principal únicamente en una sesión cifrada y autorizada, con la Mac desbloqueada y permiso de captura vigente. Al cerrarse la sesión, el iPhone SHALL retirar la última imagen.

#### Scenario: Primer cuadro presentado
- **WHEN** el iPhone inicia una sesión válida, recibe el primer cuadro y lo presenta
- **THEN** muestra la pantalla de la Mac y señala que la vista está en vivo

#### Scenario: Vista horizontal en el iPhone
- **WHEN** el usuario gira el iPhone durante una sesión en vivo
- **THEN** el cliente aprovecha la pantalla disponible en horizontal, mantiene visible todo el cuadro con su proporción original y permite usar la vista como trackpad si el control está autorizado

#### Scenario: Captura sin permiso
- **WHEN** la Mac carece de permiso para compartir su pantalla
- **THEN** el agente explica cómo concederlo y la sesión no transmite imágenes

#### Scenario: Se retira el permiso durante la captura
- **WHEN** el agente detecta que la sesión perdió el permiso de captura
- **THEN** termina la sesión e informa al iPhone para retirar la imagen y suspender el control

### Requirement: Estado de la sesión
La Mac SHALL identificar al iPhone durante la sesión y ofrecer una acción para desconectarlo. El iPhone SHALL distinguir espera, vista en vivo e interrupción.

#### Scenario: El usuario desconecta o bloquea la Mac
- **WHEN** la Mac se bloquea o el usuario termina la sesión desde su barra de menús
- **THEN** el agente deja de transmitir y el iPhone pasa a estado desconectado

#### Scenario: Se interrumpe la red
- **WHEN** falla la sesión de red
- **THEN** el iPhone retira el indicador en vivo, suspende el control y ofrece volver a conectar al recuperar la red
