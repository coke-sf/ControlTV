# Control TV

App de barra de menús para macOS que maneja una TV con Google TV / Android TV por ADB inalámbrico, usando el teclado y el trackpad del Mac. El ícono aparece solo cuando la TV está encendida.

## Qué hace

- **Control remoto desde el Mac:** flechas, Enter, Esc (mantener Esc = Inicio), escritura de texto y gestos del trackpad.
- **Instalar APK de desarrollador:** arrastra uno o varios `.apk` a la ventana y se instalan en la TV (`adb install -r -t`). Si falla, explica el motivo.
- **Subtítulos `.srt` sobre cualquier app** (app Android incluida, *Subtítulos TV*): arrastra un `.srt` y se muestra encima del reproductor.
  - Adelantar/atrasar, ir a un tiempo, pausar, y "calzar" (manual o escuchando con el micrófono).
  - Se ocultan al cambiar a otra app y se cierran al apagar la TV.

## Requisitos

- macOS 13 o superior, Xcode Command Line Tools (`swiftc`).
- `adb` (`brew install android-platform-tools`), con la TV emparejada por depuración inalámbrica.
- Para compilar *Subtítulos TV*: Android SDK (build-tools 34, platform android-34) y `openjdk@17`.

## Compilar e instalar

```bash
cd ControlTV/SubtitulosTV && zsh build.sh   # opcional: la app de subtítulos para la TV
cd .. && ./build.sh                          # Control TV en ~/Applications + LaunchAgent
```

## Elegir la TV

Por defecto usa el primer dispositivo ADB conectado. Para fijar una TV concreta (prefijos del serial ADB o `IP:`):

```bash
defaults write local.controltv tvMatch -array "adb-XXXXXXXX" "192.168.1.50:"
```

Registro: `~/Library/Logs/ControlTV.log`.

## Aviso

Úsalo solo con contenido y subtítulos que tengas derecho a ver.
