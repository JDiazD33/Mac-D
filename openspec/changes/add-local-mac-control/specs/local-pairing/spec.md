# Emparejamiento local

## Purpose

Permitir que el iPhone encuentre y autorice una Mac del usuario en la red local, con una identidad que se conserve entre conexiones.

## ADDED Requirements

### Requirement: Descubrimiento local
El cliente SHALL mostrar las Macs anunciadas en la red local y distinguir las autorizadas de las que necesitan emparejamiento.

#### Scenario: Mac nueva en la red
- **WHEN** la Mac anuncia su disponibilidad y el iPhone puede acceder a la red local
- **THEN** la Mac aparece como disponible para emparejar

#### Scenario: Acceso a la red denegado
- **WHEN** iOS deniega el acceso a la red local
- **THEN** el cliente explica cómo habilitar el permiso en Ajustes

#### Scenario: Mac encontrada con el nombre de una emparejada
- **WHEN** la Mac anunciada usa el nombre de una Mac emparejada y su identidad todavía no se ha comprobado
- **THEN** el cliente la muestra como «Por verificar» hasta comprobar su identidad, y quita la marca «Emparejada» si la comprobación falla

### Requirement: Autorización de un iPhone
La Mac SHALL exigir aprobación local para el primer emparejamiento y establecer una identidad verificable en ambos extremos.

#### Scenario: Se aprueba la solicitud
- **WHEN** el usuario aprueba localmente una solicitud vigente
- **THEN** ambos dispositivos recuerdan la identidad aprobada y pueden iniciar una sesión cifrada

#### Scenario: Solicitud rechazada o caducada
- **WHEN** falta una aprobación local vigente
- **THEN** la Mac rechaza el emparejamiento y no concede acceso a imagen ni control

#### Scenario: Código ya usado
- **WHEN** el iPhone presenta un código de emparejamiento que ya se usó
- **THEN** la Mac rechaza la solicitud sin pedir aprobación

#### Scenario: La Mac no coincide con el código
- **WHEN** la Mac que responde presenta una identidad TLS distinta de la que figura en el código
- **THEN** el iPhone deja de emparejar y no guarda esa Mac

### Requirement: Reconexión y revocación
El agente SHALL aceptar reconexiones cifradas solo de identidades emparejadas vigentes y permitir que el usuario revoque una identidad desde la Mac.

#### Scenario: Cambió la dirección de la Mac
- **WHEN** la misma Mac vuelve a aparecer en la red con otra dirección y se verifican ambas identidades
- **THEN** el iPhone puede iniciar una sesión con un toque sin volver a emparejar

#### Scenario: Se revoca un iPhone activo
- **WHEN** el usuario revoca ese iPhone desde la Mac
- **THEN** el agente termina la sesión y exige un emparejamiento nuevo para conceder acceso otra vez

#### Scenario: Otro dispositivo anuncia el mismo nombre
- **WHEN** la identidad del dispositivo encontrado difiere de la aprobada
- **THEN** el iPhone rechaza la reconexión como dispositivo emparejado

#### Scenario: Dos Macs con el mismo nombre
- **WHEN** el iPhone tiene emparejadas dos Macs con el mismo nombre
- **THEN** conserva un registro por cada identidad y trata como emparejada solo la Mac cuya identidad TLS responde

#### Scenario: Una apertura de canal coincide con una revocación
- **WHEN** la revocación de un iPhone llega mientras la Mac abre un canal de ese iPhone
- **THEN** el agente no deja ese canal abierto y exige un emparejamiento nuevo para conceder acceso otra vez
