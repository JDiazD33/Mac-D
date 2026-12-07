# Teclado remoto

## Purpose

Permitir escribir en la aplicación enfocada de una Mac autorizada desde el teclado nativo del iPhone.

## ADDED Requirements

### Requirement: Escritura durante la sesión
El cliente SHALL ofrecer un botón para abrir el teclado del iPhone durante una sesión con control autorizado. La Mac SHALL aplicar el texto confirmado y las teclas básicas en el orden recibido.

#### Scenario: Escribir texto en español
- **WHEN** el usuario abre el teclado y escribe «Mañana, café ☕» en una sesión autorizada con TextEdit enfocado
- **THEN** TextEdit recibe el texto completo y en orden, con los caracteres compuestos y el emoji conservados

#### Scenario: Usar teclas básicas
- **WHEN** el usuario envía Retorno, Borrar o una flecha desde el teclado remoto
- **THEN** la Mac ejecuta la acción de tecla correspondiente en la aplicación enfocada

### Requirement: Vigencia de la entrada de teclado
Cada evento de teclado SHALL requerir el permiso de control de la Mac y el primer cuadro presentado de su propia sesión vigente.

#### Scenario: Se interrumpe una sesión mientras se escribe
- **WHEN** se pierde el control, se bloquea la Mac o se termina la sesión con eventos de teclado pendientes
- **THEN** el iPhone desactiva la entrada y la Mac descarta esos eventos, incluso después de reconectar
