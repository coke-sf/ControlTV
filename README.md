# Control TV

Maneja una TV con **Google TV / Android TV** desde un **Mac**, por ADB inalámbrico. Son dos apps que trabajan juntas:

| App | Dónde corre | Qué hace |
|---|---|---|
| **Control TV** | MacBook (barra de menús) | Control remoto con teclado y trackpad, instalar APK arrastrándolos, cargar y sincronizar subtítulos `.srt` |
| **Subtítulos TV** (`local.subtv`) | TV (Android) | Dibuja el `.srt` encima de cualquier app de video y obedece las órdenes que le manda Control TV |

No hace falta instalar nada a mano en la TV: Control TV instala (y actualiza) Subtítulos TV la primera vez que arrastras un `.srt`.

```
┌──────────── MacBook ─────────────┐        WiFi / ADB         ┌─────────────── TV ────────────────┐
│ Control TV (barra de menús)      │  ───────────────────────▶ │ input keyevent / text  → la app   │
│  · teclado y trackpad → teclas   │   adb shell persistente   │                          al frente │
│  · arrastrar .apk  → pm install  │  ───────────────────────▶ │ Package Manager                   │
│  · arrastrar .srt  → adb push    │  ───────────────────────▶ │ Subtítulos TV (servicio + ventana │
│  · órdenes de subtítulos         │   am startservice -a …    │   superpuesta con el texto)       │
│  · micrófono → whisper.cpp       │                           │                                   │
└──────────────────────────────────┘                           └───────────────────────────────────┘
```

---

## 1. Control TV (Mac)

App de barra de menús escrita en Swift (AppKit), sin Xcode: se compila con `swiftc`.

- **Aparece sola:** revisa la TV cada 3 s. El ícono se muestra cuando la TV está encendida y se oculta (cerrando la ventana) cuando se apaga.
- **Reconecta sola:** si la TV cambió de puerto tras reiniciarse, la busca por mDNS (`adb mdns services`) y vuelve a conectar.
- **Arranca con el Mac:** `build.sh` la instala en `~/Applications/Control TV.app` y crea un LaunchAgent (`local.controltv`).
- **Rápida:** las teclas se mandan por un `adb shell` que queda abierto, agrupadas cada 40 ms.

### Teclado (con la ventana de control abierta)

| Tecla | En la TV |
|---|---|
| Escribir normal | Escribe el texto |
| ← → ↑ ↓ | Moverse |
| Enter | OK |
| Esc | Atrás · **mantener** = Inicio |
| ⌫ / Supr | Borrar |
| Tab, RePág, AvPág | Las mismas teclas |
| Inicio (fn ←) | Inicio de la TV |
| ⌘H | Inicio |
| ⌘P | Reproducir / Pausa |
| ⌘↑ / ⌘↓ | Volumen + / − |
| ⌘M | Silenciar |
| ⌘V | Pega en la TV el texto del portapapeles del Mac |
| ⌘W / ⌘Q | Cerrar la ventana de control |

### Trackpad

| Gesto | En la TV |
|---|---|
| Deslizar con 2 dedos | Moverse (↑ ↓ ← →) |
| Clic | OK |
| Clic con 2 dedos | Atrás |

La dirección del deslizamiento se puede invertir desde el menú.

### Menú de la barra

Abrir control · Inicio · Atrás · Reproducir/Pausa · Volumen · Silenciar · Invertir dirección del deslizamiento · Abrir el control al encender la TV · **Apagar TV** · Salir.

### Instalar APK de desarrollador

Arrastra a la ventana uno o varios archivos:

- `.apk` normales: se instalan con una sesión del Package Manager de la TV (`cmd package install-create -r -t`, luego `install-write` e `install-commit`). Control TV envía el archivo por `adb shell` contando los bytes, así puede mostrar el progreso real. `-r` actualiza conservando los datos y `-t` permite APK de prueba.
- **APK divididos:** `.apks`, `.xapk`, `.apkm`, o varias partes `.apk` sueltas de una misma app. Se instalan juntos y solo con las partes que sirven para el procesador de la TV. Si traen datos `.obb`, también se copian.
- Muestra una barra de progreso con MB enviados, velocidad y tiempo restante. Mientras la TV verifica e instala, la barra queda animada. Tiene botón **Cancelar**, y la instalación se corta sola si la TV deja de recibir datos por 60 s. Avisa con un sonido al terminar.
- Si falla, explica el motivo en español. Por ejemplo: firmado con otra clave, versión más nueva ya instalada, procesador o Android no compatibles, sin espacio, archivo dañado o partes faltantes.

### Subtítulos `.srt`

Arrastra un `.srt` mientras el video está en pantalla. Control TV lo convierte a UTF-8 (acepta UTF-8 y Windows-1252), lo copia a la TV y Subtítulos TV empieza a mostrarlo.

| Atajo | Botón | Acción |
|---|---|---|
| ⌘← / ⌘→ | −0,5 / +0,5 | Atrasar / adelantar 0,5 s |
| ⌥⌘← / ⌥⌘→ | −5 / +5 | Atrasar / adelantar 5 s |
| ⌘K | Calzar | Muestra en la TV la próxima frase del `.srt` |
| ⌥↑ / ⌥↓ | | Elegir la frase anterior / siguiente para calzar |
| ⌘Enter | ¡Ahora! | "Esa frase se está diciendo ahora": sincroniza ahí |
| ⌘L | 🎙 Auto | **Calzar automático:** escucha 30 s con el micrófono del Mac |
| ⌘T | Ir a… | Saltar a un tiempo (`12:30` o `1:05:00`) |
| | ⏯ | Pausar / seguir solo los subtítulos |
| ⌘⌫ | Quitar | Quitar los subtítulos |

**Calzar automático:** graba el audio de la película con el micrófono del Mac y lo transcribe con [whisper.cpp](https://github.com/ggerganov/whisper.cpp), pidiendo el texto en español (whisper traduce si el audio está en otro idioma). Después busca esas frases en el `.srt` y calcula en qué segundo va la película. Necesita `whisper-cli` y un modelo (ver Requisitos).

---

## 2. Subtítulos TV (Android)

Un único servicio (`Sub.java`) que dibuja el texto en una ventana superpuesta (`TYPE_APPLICATION_OVERLAY`) sobre la app que esté al frente. No tiene pantalla propia: se maneja solo desde Control TV.

- **Sigue el video solo:** el tiempo del `.srt` avanza únicamente mientras la TV reproduce sonido. Si pausas la película o se queda cargando, los subtítulos se detienen también.
- **Solo sobre su reproductor:**
  - Recuerda la app donde cargaste el `.srt`. Si la cargaste desde la pantalla de inicio, toma la próxima app que abras.
  - Si cambias a otra app (YouTube, el inicio…), se ocultan y el tiempo se detiene. Al volver, siguen donde iban.
  - Usar un control de subtítulos estando en otra app convierte esa app en el reproductor.
- **Se cierra al apagar la TV,** también en reposo, para que no reaparezca al encenderla.
- **Formato SRT:** cursiva, negrita, subrayado y `<font>`. Ignora etiquetas tipo `{\an8}`.

### Órdenes (por ADB)

Control TV las manda así; sirven también para probar a mano:

```bash
adb shell am startservice -n local.subtv/.Sub -a local.subtv.<ORDEN> [extras]
```

| Orden | Extras | Qué hace |
|---|---|---|
| `LOAD` | `--es file <ruta>` `[--el ms <inicio>]` | Carga un `.srt` (ruta relativa a la carpeta privada de la app) |
| `PLAY` / `PAUSE` / `TOGGLE` | | Correr / pausar los subtítulos |
| `SHIFT` | `--el ms <±ms>` | Adelantar (+) o atrasar (−) |
| `SEEK` | `--el ms <posición>` | Ir a un tiempo |
| `CALZAR` | | Abrir / cerrar el calzador |
| `PICK` | `--ei d <±1>` | Otra frase en el calzador |
| `MARK` | | "La frase del calzador se dice ahora" |
| `MSG` | `--es t <texto>` | Mostrar un aviso (los `_` se vuelven espacios) |
| `STATE` | | Escribe `posición cantidad corriendo` en `files/state` |
| `STOP` | | Quitar los subtítulos y cerrar el servicio |

### Permisos

Los concede Control TV por ADB, sin tocar la TV:

- `SYSTEM_ALERT_WINDOW`: dibujar encima de otras apps.
- `GET_USAGE_STATS`: saber qué app está al frente. Sin él, los subtítulos no se ocultan al cambiar de app.
- Lista blanca de batería (`cmd deviceidle whitelist`): algunas TV TCL no dejan arrancar el servicio sin ella.

La app es depurable (`debuggable`) para que Control TV pueda copiar el `.srt` a su carpeta privada con `run-as`.

---

## Requisitos

**Mac**
- macOS 13 o superior y Command Line Tools (`xcode-select --install`).
- `adb`: `brew install android-platform-tools`. Control TV lo busca en `/opt/homebrew/bin/adb`.
- Para el calzar automático (opcional):
  - `brew install whisper-cpp`
  - El modelo `ggml-small-q5_1.bin` en `~/Library/Application Support/ControlTV/`.

**Para compilar Subtítulos TV** (opcional, solo si la modificas)
- Android SDK en `~/Library/Android/sdk`, con `build-tools;34.0.0` y `platforms;android-34`.
- `brew install openjdk@17`.
- No usa Gradle: `build.sh` compila con `javac`, `d8`, `aapt2` y `apksigner`, y crea una clave de depuración en `~/.android/subtv-debug.keystore`.

**TV**
- Google TV / Android TV con **Opciones de desarrollador → Depuración inalámbrica** activada.
- Emparejada con el Mac: `adb pair IP:PUERTO` con el código que muestra la TV, y luego `adb connect IP:PUERTO`.
- Probado en una TCL con Google TV (Android 14).

## Compilar e instalar

```bash
git clone https://github.com/coke-sf/ControlTV.git
cd ControlTV/ControlTV
zsh SubtitulosTV/build.sh        # 1) app de la TV → SubtitulosTV/SubtitulosTV.apk
./build.sh                       # 2) app del Mac (incluye el APK de arriba) + LaunchAgent
```

Para instalar Subtítulos TV en la TV directamente, sin esperar a arrastrar un `.srt`:

```bash
zsh SubtitulosTV/build.sh install
```

## Elegir la TV

Por defecto, Control TV usa el primer dispositivo ADB conectado. Si tienes varios, fija tu TV con prefijos de su serial ADB (nombre mDNS) o de su IP:

```bash
defaults write local.controltv tvMatch -array "adb-XXXXXXXX" "192.168.1.50:"
```

## Problemas comunes

| Síntoma | Revisa |
|---|---|
| El ícono no aparece | `adb devices` debe mostrar la TV como `device`. Vuelve a `adb connect`. |
| Las teclas no llegan | Que la ventana de control tenga el foco. |
| Los subtítulos no se ven | `adb shell appops get local.subtv SYSTEM_ALERT_WINDOW` debe decir `allow`. |
| No se ocultan al cambiar de app | `adb shell appops get local.subtv GET_USAGE_STATS` debe decir `allow`. |
| Falla la instalación de un APK | El motivo sale en el aviso. El detalle está en el registro. |

Registro de Control TV: `~/Library/Logs/ControlTV.log` · Registro de la TV: `adb logcat -s SubtitulosTV`

## Estructura

```
ControlTV/
├── main.swift            Control TV: barra de menús, teclado/trackpad, APK, subtítulos
├── AutoSync.swift        Calzar automático (micrófono + whisper.cpp)
├── build.sh              Compila e instala Control TV + LaunchAgent
└── SubtitulosTV/
    ├── AndroidManifest.xml
    ├── src/local/subtv/Sub.java   Servicio que dibuja el .srt
    └── build.sh          Compila el APK sin Gradle (opcional: "install")
```

## Aviso

Úsalo solo con contenido y subtítulos que tengas derecho a ver.
