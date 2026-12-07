# Toque directo del puntero

## ADDED Requirements

### Requirement: Clic sobre la imagen remota
En el modo Toque directo, el cliente SHALL convertir un toque dentro de la imagen en un clic principal en el punto correspondiente de la pantalla compartida. Cada acción SHALL pertenecer a la sesión vigente con control autorizado y un cuadro presentado.

#### Scenario: Tocar un botón o una carpeta de Finder
- **WHEN** el usuario toca un punto de la imagen en vivo, en vertical o en cualquiera de las dos orientaciones horizontales
- **THEN** el puntero de la Mac se coloca en el punto correspondiente y aplica el clic allí como una sola acción

#### Scenario: Mostrar el punto de contacto
- **WHEN** el usuario toca o desliza el dedo dentro de la imagen en modo Toque directo
- **THEN** el iPhone muestra un círculo blanco translúcido que sigue el punto de contacto y desaparece al levantar el dedo

#### Scenario: Tocar los márgenes o una acción del visor
- **WHEN** el usuario toca una franja negra fuera de la imagen o un botón de la interfaz del iPhone
- **THEN** ese toque permanece en el iPhone y la Mac conserva la posición y el estado de su puntero

#### Scenario: Volver al trackpad
- **WHEN** el usuario elige el modo Trackpad
- **THEN** la superficie vuelve a mover el puntero de forma relativa y conserva sus gestos de clic
