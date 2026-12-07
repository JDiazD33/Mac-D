# Emparejamiento de Mac D

`MacDPairing` contiene el emparejamiento que comparten la Mac y el iPhone: las identidades TLS, el código QR de un solo uso, el protocolo entre ambos extremos y los almacenes de pares. Lo enlazan las dos apps. Usa solo APIs públicas, con los mínimos de iOS 18 y macOS 15.

## Contenido

- `DeviceIdentity` guarda una clave P-256 persistente y construye en cada arranque un certificado autofirmado ECDSA-SHA256. `SecIdentityCreate` los une. `DeviceIdentity.ephemeral()` crea una identidad en memoria para pruebas.
- `IdentityFingerprint` es el SHA-256 de la `SubjectPublicKeyInfo`. Es lo único en que confían los pares. `displayString` (por ejemplo, `D157 7A86 F4A4 2B1C`) es lo que comparan las personas.
- `PairingCode` lleva el ID de invitación, el secreto y la huella de la Mac. Su `stringValue` es el texto del QR. El secreto nunca se registra ni se muestra.
- `VerificationCode` son seis dígitos derivados de las dos huellas y del ID de invitación.
- `PairingPolicy.standard` fija los plazos: 120 segundos de invitación, 60 de aprobación, 10 de handshake y de mensaje, y cuatro conexiones a la vez.

## Uso en la Mac

- `PairingHost` es un actor. Recibe la identidad, el nombre que ven los iPhones y un `PairedDeviceStore`.
- `PairingHost.listenerParameters(for:)` devuelve TLS 1.3 con la identidad de la Mac y certificado de cliente obligatorio. Pasa cada conexión aceptada a `handle(_:)`.
- `openInvitation()` crea un código nuevo, reemplaza el anterior y rechaza la solicitud pendiente. Muestra `code.stringValue` como QR. `closeInvitation()` invalida el código y rechaza la solicitud pendiente.
- `events` tiene un único consumidor. `invitationChanged` avisa cuando cambia el código, con `nil` si se usó, caducó o se cerró. `requestReceived` trae el nombre del iPhone, su huella, los seis dígitos y el plazo. `requestFinished` informa del resultado (`approved`, `rejected`, `expired`, `cancelled` o `failed`). `attemptRejected` avisa de los intentos descartados sin preguntar, y `deviceVerified` de un iPhone que comprobó su identidad.
- `approve(_:)` y `reject(_:)` responden a una solicitud por su `id`. Son las únicas llamadas que conceden o niegan el emparejamiento.
- `channels` tiene un único consumidor. Entrega un `AuthorizedChannel` por cada canal que un iPhone emparejado abre y la Mac autoriza, en orden de llegada. El consumidor llama a `close()` cuando termina su trabajo.
- `revoke(_:)` borra el registro de un iPhone por su huella, cierra todas sus conexiones y canales, y emite `deviceRevoked`. Si borrar el registro falla, cierra las conexiones igualmente y lanza el error. El iPhone solo vuelve a emparejarse con un código nuevo y una aprobación nueva.

## Uso en el iPhone

- `PairingClient` recibe la identidad del iPhone y su nombre.
- `pair(code:at:hostName:onAwaitingApproval:)` exige que la identidad TLS de la Mac coincida con la huella del código. No confía en la primera conexión. Cuando la Mac muestra la solicitud, `onAwaitingApproval` recibe los seis dígitos. Si la Mac aprueba, devuelve un `PairedDevice` con la huella del QR, que la app guarda con `KeychainPairedDeviceStore.save(_:)`.
- `verify(_:at:)` comprueba una Mac emparejada contra la huella guardada. Lanza `identityMismatch` si la Mac presenta otra identidad, y `notTrusted` si ya no reconoce el iPhone.
- `identify(at:among:)` comprueba qué Mac de la lista `among` responde en un extremo. Devuelve `.trusted(device)` si esa Mac sigue reconociendo el iPhone, o `.revoked(device)` si la revocó. La conexión solo acepta una huella de la lista. Cualquier otra lanza `identityMismatch` antes de que el iPhone presente su certificado, y una lista vacía lanza `identityMismatch` sin conectar. El paquete no borra registros: al recibir `.revoked`, la app llama a `remove(_:)` de su almacén.
- `openChannel(_:to:at:)` abre un `AuthorizedChannel` con una Mac emparejada, después de verificar las dos identidades. La conexión queda fijada a la huella de esa Mac. Lanza `notTrusted` si la Mac ya no reconoce el iPhone. Si se cancela la tarea antes de devolver el canal, la conexión se cierra.
- Los métodos lanzan `PairingError`, o `CancellationError` si se cancela la tarea. Cancelar cierra la conexión en el acto.

## Canales autorizados

`AuthorizedChannel` es un canal abierto después de verificar las dos identidades. Guarda:

- `id`: un UUID nuevo para cada canal, en cada extremo. El estado de la sesión se vincula a ese valor, no al contenido de los mensajes.
- `peer`: el dispositivo emparejado del otro extremo.
- `kind`: el `ChannelKind` que eligió el iPhone al abrirlo, `control`, `control-v2`, `video` o `system-audio-v1`.
- `connection` y `queue`: la conexión TLS ya establecida y la cola donde se ejecutan sus callbacks.

El consumidor llama a `close()` cuando termina su trabajo. Al entregarlo, el paquete deja de gestionar la conexión y no la cierra al terminar la negociación. Si la Mac revoca el iPhone, el canal se cierra. Cada reconexión abre un canal nuevo con un UUID nuevo.

Para una sesión con video y control, el agente entrega cada canal a `SessionChannelBinding.offer(control:)` o `accept(video:)` según su tipo. El iPhone llama a `SessionChannelBinding.connect(control:openVideo:)` con un canal de control y una operación que abre video a la misma Mac. La negociación termina antes de que los consumidores lean o escriban datos de video o puntero. El resultado ofrece un `AuthorizedChannelIO` por canal con lecturas acotadas y escrituras cancelables. Usa el UUID de `BoundSessionChannels` para la sesión local y cierra ambos canales al terminar. En la Mac, `close(sessionID:)` libera además el lugar de esa sesión.

El cliente actualizado intenta `control-v2` para toque directo y teclado. Si ese canal ya autenticado termina antes de entregar el primer byte de la oferta, el cliente puede intentar una vez con `control`. El enlace expone el formato reconocido y un identificador de diagnóstico derivado del token, común a ambos extremos.

Al activar **Audio**, el iPhone abre `system-audio-v1` con la misma Mac. Cada extremo usa `BoundSessionChannels.bindAudio(_:as:)` y comprueba la huella autenticada. El agente envía un reto aleatorio de 32 bytes y comprueba un HMAC-SHA256 calculado con el secreto intercambiado al enlazar control y video. El reto caduca a los cinco segundos y solo admite una respuesta en ese canal. El enlace admite un canal de audio a la vez. Silenciar lo cierra incluso durante la negociación. Cada reactivación usa una conexión y un reto nuevos.

## Protocolo

- Cada mensaje es JSON precedido de su longitud en 4 bytes, en big-endian. El primer mensaje del cliente indica `pair`, `verify` o `channel`.
- `pair` envía el ID de invitación, el nombre del iPhone y `HMAC-SHA256(secreto, ID ‖ huella de la Mac ‖ huella del iPhone)`.
- La Mac rechaza sin preguntar: `invalid` (ID desconocido o prueba incorrecta), `expired` (código caducado o cerrado) o `alreadyUsed` (código ya presentado). Un intento que nombra la invitación vigente la consume, aunque la prueba falle.
- `channel` abre un canal autorizado. Lleva el campo `channel`, con un valor válido de `ChannelKind` (de 1 a 32 caracteres: letras minúsculas, dígitos y guiones). Con `channel` el campo es obligatorio, y con los demás propósitos no se admite. La Mac responde `authorized` si el iPhone sigue emparejado, o `notTrusted` si no. La versión del protocolo sigue siendo 1, y un valor desconocido en cualquier campo o estado es una violación del protocolo.

## Almacenamiento

- En iOS se usa el llavero de protección de datos. En macOS, `KeychainConfiguration.app(service:)` usa el llavero de inicio de sesión (`usesDataProtectionKeychain: false`), porque el de protección de datos exige un perfil de aprovisionamiento ([TN3137](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)).
- Servicios: `com.macd.host` en la Mac y `com.macd.client` en el iPhone.
- `<service>.identity` guarda la clave privada P-256 como contraseña genérica. El certificado no se guarda: se reconstruye en cada arranque.
- `<service>.paired-devices` guarda un elemento por par, con la huella en hexadecimal como cuenta y el `PairedDevice` en JSON como datos. `revoke(_:)` borra uno con `remove(_:)`.
- `InMemoryPairedDeviceStore` y `DeviceIdentity.ephemeral()` no tocan el llavero.

## Verificación

Desde la raíz de Mac D, ejecuta:

```sh
swift test --package-path Pairing
```

Las pruebas de llavero crean elementos temporales en el llavero de inicio de sesión, con servicios que empiezan por `com.macd.tests.`, y los borran al terminar. La cámara, el permiso de red local y el llavero con firma se comprueban solo en un iPhone físico, según el [README del proyecto](../README.md).
