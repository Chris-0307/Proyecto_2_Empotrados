# Proyecto 2 — Reproductor de audio en DE1-SoC

**CE-1113 Sistemas Empotrados — II semestre 2026**

**Integrantes:** Christian Navarro, Jorge Gutiérrez, Mauricio Luna, Mauro Navarro.

## Propósito

Este proyecto implementa un reproductor de audio WAV autónomo sobre la plataforma heterogénea **Terasic DE1-SoC** (Cyclone V SoC). El **HPS (ARM Cortex-A9)** ejecuta Linux embebido para gestionar el sistema de archivos en tarjeta SD, la decodificación/remuestreo WAV, el control de reproducción y la interfaz de usuario; la **FPGA** implementa los periféricos de audio (WM8731), video VGA, ADC para control de volumen, botones con interrupción, displays de 7 segmentos y un **filtro FIR pasa-bajos estéreo personalizado en SystemVerilog** conectado por Avalon-MM.

### Estructura del repositorio

| Ruta | Contenido |
|---|---|
| `hw/` | Diseño FPGA: top-level Verilog (`hw/src/`), IP personalizado `fir_core` / `fir_mmio` (`hw/ip/audio_dsp/`), scripts Tcl de Platform Designer (`hw/scripts/`), testbenches (`hw/sim/`) y `Makefile` |
| `sw/` | Aplicación en C (`player.c`, `player_latency.c`), driver de kernel por interrupciones (`sw/drivers/buttons.c`), servicio de arranque (`sw/scripts/reproductor`), pruebas en placa (`sw/tests/`) y utilidades (`sw/tools/`) |
| `docs/` | Documentación técnica de diseño, métricas de recursos/potencia, mediciones de latencia, logs y evidencias visuales (`docs/evidencias/assets/`) |
| `tools/` | Script `generate_fir.py` para diseño y cuantización Q1.15 de los coeficientes del filtro FIR |

---

## Arquitectura del sistema

El sistema adopta una partición **HPS + acelerador DSP en FPGA**: Linux facilita la lectura de archivos WAV y la gestión de metadatos, mientras que el filtrado FIR pasa-bajos y las interfaces físicas de tiempo real se ejecutan en hardware. La justificación de alternativas y la tabla detallada de partición HW/SW se encuentran en [docs/diseno_sistema.md](docs/diseno_sistema.md#2-partición-hardwaresoftware).

### Arquitectura de hardware (SoC en DE1-SoC)

```mermaid
flowchart TB
  subgraph CLK["Dominios de reloj (FPGA)"]
    C50["CLOCK_50 (50 MHz)"] --> P100["System_PLL_100 (100 MHz + DRAM_CLK)"]
    C2["CLOCK2_50 (50 MHz)"] --> PVGA["VGA_PLL (25 MHz)"]
    C3["CLOCK3_50 (50 MHz)"] --> PAUD["Audio PLL (AUD_XCK)"]
  end

  subgraph HPS["HPS — ARM Cortex-A9 (Linux Poky)"]
    CPU["CPU ARM / player.c + buttons.ko"]
    SD["Tarjeta SD (WAV)"] --> CPU
  end

  CPU <-->|"Puente LW-H2F (0xFF200000)"| LW["Interconexión Avalon-MM (control y DSP)"]
  CPU -->|"Puente H2F (0xC0000000)"| H2F["Interconexión Avalon-MM (memorias VGA)"]

  LW <--> FIR["Audio_FIR — fir_mmio (2x fir_core Q1.15)"]
  LW <--> AUD["Audio IP (FIFOs) + AV_Config (I2C)"] --> WM["Codec WM8731 / LINE OUT"]
  LW <--> BTN["PIO Pushbuttons (KEY0..KEY3)"]
  BTN -.->|"IRQ f2h_irq0[1] (GIC SPI 73)"| CPU
  AUD -.->|"IRQ f2h_irq0[6] (GIC SPI 78)"| CPU
  LW <--> TMR["Interval_Timer (GIC SPI 72) + SysID"]
  LW <--> SW["PIO Slider_Switches (SW1:SW0)"]
  LW <--> ADC["ADC Controller (ADC_IN0)"]
  LW --> DISP["PIO LEDs + Time_BCD"] --> SEG["seg7_bcd x4 (HEX3..HEX0)"]

  H2F --> VMEM["Pixel_Buffer (320x240) + Char_Buffer (80x60)"] --> VGA["VGA Subsystem -> DAC ADV7123"]
```

**Módulos HDL principales (`hw/`):**

| Módulo | Archivo | Función |
|---|---|---|
| `DE1_SoC_Reproductor` | [hw/src/DE1_SoC_Reproductor.v](hw/src/DE1_SoC_Reproductor.v) | Top-level FPGA: instancia los PLL, el SoC `Computer_System`, los 4 decodificadores `seg7_bcd` e invierte la polaridad de `KEY[3:0]` |
| `seg7_bcd` | [hw/src/seg7_bcd.v](hw/src/seg7_bcd.v) | Decodificador combinacional BCD a 7 segmentos (ánodo común, activo en bajo) para mostrar `MM:SS` en `HEX3..HEX0` |
| `System_PLL_100` / `VGA_PLL` | [hw/src/System_PLL_100.v](hw/src/System_PLL_100.v), [hw/src/VGA_PLL.v](hw/src/VGA_PLL.v) | Generan los relojes de `100 MHz` (sistema y SDRAM desfasada `-3 ns`) y `25 MHz` (pixel VGA) |
| `fir_core` | [hw/ip/audio_dsp/fir_core.sv](hw/ip/audio_dsp/fir_core.sv) | Núcleo FIR secuencial mono de 31 taps (`Q1.15`), FSM de 4 estados (`IDLE`, `MAC`, `SCALE`, `OUTPUT`), acumulador de 40 bits y saturación PCM16 |
| `fir_mmio` | [hw/ip/audio_dsp/fir_mmio.sv](hw/ip/audio_dsp/fir_mmio.sv) | Envoltorio esclavo Avalon-MM de 32 bits que sincroniza dos instancias de `fir_core` para filtrado estéreo paralelo |

### Arquitectura de software (Linux, driver y reproductor)

```mermaid
flowchart LR
  subgraph KRN["Espacio de kernel (Linux 3.12)"]
    IRQ["IRQ GIC SPI 73 (KEY0..KEY3)"] --> DRV["buttons.ko (ISR + spinlock + waitqueue)"]
    DRV --> DEV["/dev/fpga_buttons"]
  end

  subgraph USR["Espacio de usuario — player.c"]
    WAV["WAV en SD (8 / 16 / 44.1 kHz)"] --> RD["read_wav / read_frame"]
    RD --> RS["Remuestreo lineal a 44.1 kHz"]
    RS --> FLT{"apply_filter (SW1:SW0)"}
    FLT -->|"00"| BYP["Bypass"]
    FLT -->|"01"| FHW["FIR HW (MMIO 0xFF205000)"]
    FLT -->|"10"| FHP["Pasa-altos (C)"]
    FLT -->|"11"| FECO["Eco 150 ms (C)"]
    BYP & FHW & FHP & FECO --> VOL["Ganancia digital (ADC_IN0)"]
    VOL --> FIFO["send_frame -> Audio FIFO"]

    DEV -->|"read O_NONBLOCK + antirrebote 150 ms"| CTRL["play / main (control de estado y pista)"]
    CTRL --> UI["display_time / vga_line / show (HEX, LEDs, VGA)"]
  end
```

**Módulos y funciones principales de software (`sw/`):**

| Componente | Archivo | Funciones / API principales | Descripción |
|---|---|---|---|
| Reproductor principal | [sw/player.c](sw/player.c) | `read_wav()`, `read_frame()` | Valida encabezados RIFF/WAVE, lee metadatos `LIST/INFO` (`INAM`, `IART`, `IPRD`) y extrae muestras PCM16 progresivamente |
| Acceso MMIO | [sw/player.c](sw/player.c) | `rd()`, `wr()` | Lectura y escritura de registros físicos de la FPGA mediante `mmap()` sobre `/dev/mem` con punteros `volatile` |
| Control DSP | [sw/player.c](sw/player.c) | `reset_filter()`, `apply_filter()`, `esperar_fir()` | Reinicia historial de filtros, ejecuta el protocolo MMIO del FIR hardware o aplica los filtros en C |
| Audio y salidas | [sw/player.c](sw/player.c) | `audio_space()`, `send_frame()`, `display_time()`, `vga_line()`, `show()` | Alimenta las FIFOs del WM8731, actualiza tiempo BCD en `HEX3..HEX0`, estado en LEDs y metadatos en memoria VGA (80x60, stride 128) |
| Control y bucle | [sw/player.c](sw/player.c) | `start_buttons()`, `buttons()`, `play()`, `main()` | Lee eventos no bloqueantes desde `/dev/fpga_buttons`, aplica antirrebote de 150 ms, gestiona remuestreo, volumen y cambio de pistas |
| Driver de botones | [sw/drivers/buttons.c](sw/drivers/buttons.c) | `buttons_irq()`, `buttons_read()`, `buttons_poll()`, `buttons_init()` | Registra la IRQ 73 del PIO de botones, limpia `EDGE_CAPTURE`, protege la máscara de eventos con `spinlock` y expone `/dev/fpga_buttons` como `miscdevice` |

> **Diagramas complementarios ya documentados en `docs/`:**
> - Máquina de estados del reproductor (`PLAY` / `PAUSA` / `STOP`): ver [docs/diseno_sistema.md — Sección 3](docs/diseno_sistema.md#3-diseño-de-software).
> - Diagrama interno estéreo de `fir_mmio` y diagrama temporal por ciclo de reloj: ver [docs/diseno_sistema.md — Sección 4](docs/diseno_sistema.md#4-diseño-del-hardware-personalizado).

---

## Interfaz del módulo de hardware personalizado (`Audio_FIR`)

El acelerador DSP (`fir_mmio`, instanciado como `Audio_FIR` en `0xFF205000`) implementa un filtro FIR pasa-bajos estéreo de **31 taps** en punto fijo **Q1.15** (frecuencia de corte nominal `3 kHz` a `44.1 kHz`, ventana Hamming, suma de coeficientes `32768`). Cada canal utiliza un único bloque multiplicador-acumulador (MAC) secuencial con acumulador de 40 bits y saturación simétrica a `[-32768, +32767]`.

### Interfaz Avalon-MM (`fir_mmio_hw.tcl`)

| Puerto | Dirección | Ancho | Descripción |
|---|---|---|---|
| `clk` | Entrada | 1 bit | Reloj del sistema (`100 MHz`) |
| `reset_n` | Entrada | 1 bit | Reset asíncrono activo en bajo (desactivación sincronizada) |
| `address` | Entrada | 2 bits | Dirección de registro en palabras (`0..3`) |
| `read` / `write` | Entrada | 1 bit c/u | Solicitud de lectura/escritura (0 estados de espera, latencia de lectura = 0) |
| `writedata` | Entrada | 32 bits | Datos escritos desde el HPS |
| `readdata` | Salida | 32 bits | Datos leídos hacia el HPS (multiplexor combinacional) |

### Mapa de registros de `Audio_FIR` (base `0xFF205000`)

| Palabra | Offset (byte) | Registro | Acceso | Campos y función |
|---:|---:|---|---|---|
| `0` | `0x00` | `CONTROL` | W | `bit 0 = soft_reset`: escribir `1` genera un pulso de 1 ciclo que reinicia ambos núcleos `fir_core` y limpia sus líneas de retardo |
| `1` | `0x04` | `STATUS` | R | `bit 0 = ready` (`1` si ambos canales aceptan muestra y no hay reset); `bit 1 = valid` (`1` cuando ambos canales tienen salida lista) |
| `2` | `0x08` | `DATA_IN` | W | `[15:0]` muestra canal izquierdo (PCM16 signed); `[31:16]` muestra canal derecho (PCM16 signed). Se ignora si `ready == 0` |
| `3` | `0x0C` | `DATA_OUT` | R | `[15:0]` salida filtrada izquierda; `[31:16]` salida filtrada derecha. Leer con `valid == 1` consume la muestra y devuelve ambos núcleos a `IDLE` |

### Protocolo de operación desde software

1. *(Opcional al activar el filtro o cambiar de pista)* Escribir `1` en `CONTROL` (`0x00`) para limpiar el historial.
2. Consultar `STATUS` (`0x04`) hasta que `bit 0` (`ready`) sea `1`.
3. Escribir el par estéreo `{R[15:0], L[15:0]}` en `DATA_IN` (`0x08`). El núcleo procesa 31 ciclos `MAC` + 1 ciclo `SCALE` (~320 ns ideales a 100 MHz).
4. Consultar `STATUS` (`0x04`) hasta que `bit 1` (`valid`) sea `1`.
5. Leer el resultado estéreo en `DATA_OUT` (`0x0C`); esta lectura libera ambos núcleos para el siguiente frame.

---

## Filtros digitales implementados

| `SW1:SW0` | Filtro | Ejecución | Algoritmo / Parámetros |
|---|---|---|---|
| `00` | Bypass | Software (`player.c`) | Paso directo sin modificar la señal antes del control de volumen |
| `01` | Pasa-bajos FIR | Hardware (`Audio_FIR`) | Convolución de 31 taps Q1.15 (`fc = 3 kHz` @ `44.1 kHz`, ventana Hamming), saturado a PCM16 |
| `10` | Pasa-altos | Software (`player.c`) | Estimación de baja frecuencia `low += (x - low) / 12`; salida `y = x - low` |
| `11` | Eco | Software (`player.c`) | Buffer circular de 7200 frames (~150 ms); mezcla `y = (2 * x + old) / 3` |

---

## Mapa de memoria e interrupciones (HPS)

### Puente Lightweight HPS-to-FPGA (base `0xFF200000`)

| Dirección física | Offset | Componente | IRQ (GIC SPI) | Uso |
|---|---:|---|---|---|
| `0xFF200000` | `0x0000` | `LEDs` | — | Indicadores de estado (play/pausa/stop) y filtro activo |
| `0xFF200020` | `0x0020` | `Time_BCD` | — | Tiempo `MM:SS` en BCD (16 bits) hacia `seg7_bcd` (`HEX3..HEX0`) |
| `0xFF200040` | `0x0040` | `Slider_Switches` | — | Selección de filtro digital (`SW1:SW0`) |
| `0xFF200050` | `0x0050` | `Pushbuttons` | `f2h_irq0[1]` (SPI 73) | Botones `KEY0..KEY3` con captura de flanco y driver `buttons.ko` |
| `0xFF202000` | `0x2000` | `Interval_Timer` | `f2h_irq0[0]` (SPI 72) | Temporizador del SoC base |
| `0xFF202040` | `0x2040` | `SysID` | — | Identificador del bitstream para diagnóstico |
| `0xFF203000` | `0x3000` | `AV_Config` | — | Configuración I2C del codec de audio WM8731 |
| `0xFF203010` | `0x3010` | `VGA rgb_slave` | — | Control del subsistema de video VGA |
| `0xFF203020` | `0x3020` | `Pixel DMA` | — | Registro de control DMA del framebuffer (vía traductor) |
| `0xFF203030` | `0x3030` | `Char buffer DMA` | — | Registro de control DMA del buffer de caracteres |
| `0xFF203040` | `0x3040` | `Audio` | `f2h_irq0[6]` (SPI 78) | FIFOs estéreo de salida hacia el codec WM8731 |
| `0xFF204000` | `0x4000` | `ADC` | — | Controlador ADC (canal `ADC_IN0`, potenciómetro de volumen) |
| `0xFF205000` | `0x5000` | `Audio_FIR` | — | **Filtro FIR estéreo personalizado (`fir_mmio`)** |

### Puente HPS-to-FPGA (base `0xC0000000`)

| Dirección física | Componente | Uso |
|---|---|---|
| `0xC8000000` | `Pixel_Buffer` | Framebuffer on-chip de 320×240 (16 bits/píxel) para fondo VGA |
| `0xC9000000` | `Char_Buffer` | Memoria de caracteres 80×60 (stride 128) para metadatos y estado |

---

## Dependencias y configuración del entorno de desarrollo

- **Host de desarrollo:** Ubuntu 24.04 con **Quartus Prime Lite 25.1std** (soporte Cyclone V y biblioteca **Intel University Program IP**).
- **Herramientas CLI:** `make`, compilador cruzado `arm-linux-gnueabihf-gcc`, `iverilog` / `vvp` (Icarus Verilog), `python3`, `ffmpeg`, `picocom` y `openssh-client`.
- **Placa destino:** DE1-SoC con Linux Poky 8.0, kernel `3.12.0-00307-g507abb4-dirty`.
- **Compilación de driver:** árbol del kernel Linux de la placa (commit `507abb469931ebf60cc12b48dbd13611c11d2af3`) y toolchain cruzado **GCC ARM 4.9.4**.

Instalación de paquetes y variables de entorno en Ubuntu:

```sh
sudo apt update
sudo apt install make gcc-arm-linux-gnueabihf iverilog python3 ffmpeg picocom openssh-client
export QUARTUS_ROOTDIR="$HOME/altera_lite/25.1std/quartus"
export PATH="$QUARTUS_ROOTDIR/bin:$QUARTUS_ROOTDIR/sopc_builder/bin:$PATH"
```

---

## Compilación

### 1. Hardware con Platform Designer y Quartus

El sistema de Platform Designer se construye de forma reproducible a partir de los scripts Tcl en `hw/scripts/` mediante `hw/Makefile`:

```sh
cd hw
make all
make power
```

| Objetivo `make` | Acción |
|---|---|
| `make check` | Verifica la instalación de Quartus, `qsys-script` y los IP del University Program |
| `make qsys` | Copia `ip/audio_dsp` y genera los subsistemas y `Computer_System.qsys` vía `qsys-script` |
| `make generate` | Genera el HDL sintetizable del SoC con `qsys-generate` |
| `make compile` | Compila el proyecto `DE1_SoC_Reproductor` en Quartus y genera `.sof` y reportes |
| `make rbf` | Convierte `.sof` a `.rbf` comprimido (modo FPP) para carga desde Linux/U-Boot |
| `make header` | Genera `sw/include/hw_addrs.h` a partir de `Computer_System.sopcinfo` |
| `make power` | Ejecuta Quartus Power Analyzer y genera el resumen de disipación térmica |
| `make program` | *(Opcional)* Programa la FPGA directamente por JTAG (`@2`) |

Los artefactos y reportes quedan en `hw/build/` (incluyendo `DE1_SoC_Reproductor.sof` y `DE1_SoC_Reproductor.rbf`).

### 2. Reproductor en C (compilación cruzada)

Desde la raíz del repositorio:

```sh
cd sw
arm-linux-gnueabihf-gcc -Wall -O2 -static player.c -o player_v4 -lm
```

*(También se provee [sw/Makefile](sw/Makefile) para compilar `player` con `make`.)*

### 3. Módulo del kernel (`buttons.ko`)

Con el árbol del kernel del HPS (commit `507abb469931ebf60cc12b48dbd13611c11d2af3`), la configuración original de la placa (`/proc/config.gz` con `CONFIG_LOCALVERSION_AUTO` deshabilitado) y GCC 4.9.4:

```sh
export ARCH=arm
export CROSS_COMPILE="$HOME/empotrados/kernel-de1/gcc-4.9.4-nolibc/arm-linux-gnueabi/bin/arm-linux-gnueabi-"
export LOCALVERSION=-00307-g507abb4-dirty
cd ~/empotrados/kernel-de1/linux-socfpga-507abb469931ebf60cc12b48dbd13611c11d2af3
make olddefconfig
make -j2 HOSTCFLAGS="-O2 -Wall -fcommon" modules_prepare
```

Luego, desde `sw/drivers/` (ajustando `KDIR` en el Makefile si la ruta del kernel difiere, y agregando bibliotecas de compatibilidad a `LD_LIBRARY_PATH` si el GCC antiguo lo requiere):

```sh
make clean && make
modinfo buttons.ko   # Confirmar que vermagic coincide con `uname -r` en la placa
```

---

## Instalación, arranque y ejecución

### Preparación de la tarjeta SD

La tarjeta SD con Linux compatible debe contener en `/home/root/`:
- `DE1_SoC_Reproductor.rbf`, `buttons.ko` y `player_v4`.
- `canciones/` con al menos 10 archivos WAV PCM de 16 bits (mono o estéreo, `8`, `16` o `44.1 kHz`).

Los archivos musicales comerciales no se incluyen en el repositorio. Para generar pistas WAV compatibles con metadatos RIFF `LIST/INFO`:

```sh
ffmpeg -i entrada.mp3 -c:a pcm_s16le -ar 16000 -ac 2 \
  -metadata title="Cancion de prueba" -metadata artist="Grupo Proyecto 2" \
  -metadata album="Pruebas" pista01.wav
```

Transferir binarios, canciones y el script `sw/scripts/reproductor` hacia la placa con `scp -O` (compatible con el cliente SSH antiguo de Poky). El procedimiento detallado para instalar el servicio de arranque automático en `/etc/init.d/reproductor` (enlaces `rcS.d`, configuración de `MSEL` y optimización de U-Boot) está en [sw/scripts/README.md](sw/scripts/README.md).

> **Precaución:** No reprogramar la FPGA mientras `player_v4` o `buttons.ko` estén activos accediendo a registros MMIO.

### Ejecución automática y manual

- **Arranque automático:** al encender la DE1-SoC preparada, el servicio `/etc/init.d/reproductor` programa la FPGA, habilita los puentes, carga `buttons.ko` y lanza `player_v4` con `PLAYER_ADC=1` y `PLAYER_VGA=1` en ~8 s.
- **Control del servicio en la placa:**
  ```sh
  /etc/init.d/reproductor stop
  /etc/init.d/reproductor start
  ```
- **Ejecución manual** (con la FPGA programada, `buttons.ko` cargado y sin otra instancia activa):
  ```sh
  cd /home/root
  insmod buttons.ko
  PLAYER_ADC=1 PLAYER_VGA=1 ./player_v4 44100 canciones/*.wav
  ```

### Controles físicos y conexiones

Conectar parlantes amplificados o audífonos a `LINE OUT`, el monitor VGA (`640×480`) y el potenciómetro lineal **B10K**:
- **Potenciómetro B10K:** extremos a `3.3 V` (`GPIO0` pin 29) y `GND` (`GPIO0` pin 30); cursor a `ADC_IN0` (`J15` pin 2). Verificar numeración y realizar el cableado con la placa apagada. El software aplica un límite de seguridad de 30% a escala completa del ADC (~24% máximo efectivo con alimentación de 3.3 V).

| Control | Función |
|---|---|
| `KEY0` | Play / Pausa (también reanuda desde Stop) |
| `KEY1` | Stop |
| `KEY2` | Pista anterior |
| `KEY3` | Pista siguiente |
| `SW1:SW0` | Selección de filtro (`00` Bypass, `01` FIR HW, `10` Pasa-altos SW, `11` Eco SW) |
| `HEX3..HEX0` | Tiempo transcurrido de la pista en formato `MM:SS` |
| `LEDR` | Indicadores de estado de reproducción y filtro activo |

---

## Pruebas, métricas y evidencias

### 1. Verificación de los filtros digitales (simulación y placa)

Para ejecutar los testbenches autocontenidos del FIR desde la raíz del repositorio:

```sh
bash hw/sim/run_fir.sh
iverilog -g2012 -s tb_fir_mmio -o /tmp/tb_fir_mmio \
    hw/ip/audio_dsp/fir_core.sv hw/ip/audio_dsp/fir_mmio.sv hw/sim/tb_fir_mmio.sv
vvp /tmp/tb_fir_mmio
```

- **`tb_fir_core`**: verificó la integridad de los 31 coeficientes Q1.15 (`suma = 32768`) y **525 muestras** contra un modelo de referencia de 64 bits (impulso, backpressure, DC positiva/negativa, extremos y datos aleatorios). En la prueba de respuesta en frecuencia pasa-bajos se obtuvo una ganancia aproximada de **`0.9723` a 1 kHz** (banda de paso) y **`0.0009` a 12 kHz** (atenuación > 60 dB en banda de rechazo).
- **`tb_fir_mmio`**: validó el estado inicial de `STATUS`, la transición a ocupado, el cálculo estéreo simultáneo (`L = +32767 -> +6`, `R = -32768 -> -7` con `h[0] = 7` en Q1.15) y el reinicio del historial vía `CONTROL[0]`.
- **Verificación en placa**: la interfaz MMIO del FIR se probó directamente desde Linux mediante [sw/tests/test_fir.c](sw/tests/test_fir.c), y los cuatro modos (`Bypass`, `FIR HW`, `Pasa-altos SW` y `Eco SW`) se comprobaron en tiempo real conmutando `SW1:SW0` durante la reproducción y midiendo su latencia de cambio.

![Simulación de tb_fir_core](docs/evidencias/assets/sim_tb_fir_core.jpeg)
*Figura 1. Salida de `hw/sim/run_fir.sh` (`tb_fir_core`): 525 muestras verificadas y atenuación pasa-bajos entre 1 kHz y 12 kHz.*

![Simulación de tb_fir_mmio](docs/evidencias/assets/sim_tb_fir_mmio.jpeg)
*Figura 2. Simulación de `tb_fir_mmio`: validación de registros Avalon-MM, procesamiento estéreo y soft-reset.*

### 2. Integración en Platform Designer, recursos, potencia y temporización

| Métrica | Valor observado | Referencia |
|---|---|---|
| Lógica total del SoC | `4756 ALMs` (15% de 32070), `7021` registros | [docs/recursos_y_potencia.md](docs/recursos_y_potencia.md) |
| Memoria embebida / bloques RAM | `2,209,664 bits` (54%), `276` bloques (70%) | [docs/recursos_y_potencia.md](docs/recursos_y_potencia.md) |
| Recursos del `Audio_FIR` estéreo | `386.4 ALMs` (~8.1% del SoC), `1326` registros, `2 DSP` (2%) | [docs/recursos_y_potencia.md](docs/recursos_y_potencia.md) |
| Potencia térmica estimada del SoC | `911.94 mW` (compilación final 27/11; confianza baja PowerPlay) | [docs/recursos_y_potencia.md](docs/recursos_y_potencia.md) |
| Potencia estimada del `Audio_FIR` | `7.41 mW` (~0.81% del SoC: 3.77 mW L, 3.52 mW R, 0.12 mW MMIO) | [docs/recursos_y_potencia.md](docs/recursos_y_potencia.md) |
| Temporización (multicorner, SDC corregido) | Peor setup global `+0.030 ns`, hold `+0.077 ns`, VGA setup `+18.244 ns` | [docs/recursos_y_potencia.md](docs/recursos_y_potencia.md) |

![Generación Qsys con Audio_FIR](docs/evidencias/assets/qsys_generacion_audio_fir.jpeg)
*Figura 3. Generación de sistemas `.qsys` con `make qsys` y verificación de la instancia `Audio_FIR` (`fir_mmio 1.0`) en `Computer_System.qsys`.*

![Generación HDL y hw_addrs.h](docs/evidencias/assets/qsys_hdl_y_hw_addrs.jpeg)
*Figura 4. Generación de HDL (`make generate`) y encabezado de direcciones (`make header`) confirmando `AUDIO_FIR_BASE = 0x5000` (offset LW-H2F → `0xFF205000`).*

![Reporte Power Analyzer](docs/evidencias/assets/quartus_power_analyzer.jpeg)
*Figura 5. Resumen de `make power` en Quartus Power Analyzer (corrida del 25/11: `915.36 mW`; la compilación integrada final del 27/11 reportó `911.94 mW`, detallada en [docs/recursos_y_potencia.md](docs/recursos_y_potencia.md)).*

### 3. Driver de interrupciones (`buttons.ko`) y latencias internas

Se verificó la coincidencia del `vermagic` del módulo `buttons.ko` con el kernel de la DE1-SoC, su carga limpia en memoria (`insmod`), la creación de `/dev/fpga_buttons` y el conteo real de interrupciones en `/proc/interrupts` sobre la **IRQ GIC 73**.

Las latencias internas se midieron con `sw/player_latency.c` sobre 150 eventos (10 pistas de prueba). Los tiempos corresponden a la latencia interna medida en software (`clock_gettime(CLOCK_MONOTONIC)`) y no incluyen el retardo analógico del codec ni la cola completa hasta el parlante:

| Categoría | N | Mínimo (ms) | Promedio (ms) | Máximo (ms) | Límite de diseño |
|---|---:|---:|---:|---:|---:|
| Botones (`KEY0..KEY3`) | 61 | `0.020` | `0.022`–`0.473` | **`1.526`** (`KEY2`) | `< 200 ms` |
| Cambio de filtro (Bypass / FIR / Pasa-altos / Eco) | 69 | `0.014` | `0.019`–`0.027` | **`0.034`** (`FIR`) | `< 100 ms` |
| Cambio de pista (anterior / siguiente) | 20 | `0.185` | `0.554` | **`1.786`** | `< 2000 ms` |

![Verificación modinfo de buttons.ko](docs/evidencias/assets/driver_buttons_modinfo.jpeg)
*Figura 6. Compilación de `buttons.ko` y validación de `vermagic` (`3.12.0-00307-g507abb4-dirty SMP mod_unload ARMv7 p2v8`).*

![Carga de buttons.ko e IRQ 73](docs/evidencias/assets/driver_buttons_carga_irq73.jpeg)
*Figura 7. Inserción de `buttons.ko`, verificación en `lsmod`, nodo `/dev/fpga_buttons` y registro de la IRQ 73 en `/proc/interrupts`.*

![Incremento de interrupciones fpga_buttons](docs/evidencias/assets/driver_buttons_interrupciones.jpeg)
*Figura 8. Incremento del contador de interrupciones de `fpga_buttons` (25 → 29) al presionar botones físicos en la placa.*

![Mediciones de latencia de filtro y botones](docs/evidencias/assets/medicion_latencias_botones_filtro.jpeg)
*Figura 9. Registro de latencias internas durante conmutación de filtros (`Pasa-bajos FIR (HW)`, `Bypass`) y eventos de `KEY0..KEY2`.*

### 4. Reproducción, arranque automático, montaje físico e interfaz VGA

Se validó la reproducción secuencial de pistas WAV de `8 kHz`, `16 kHz` y `44.1 kHz` con remuestreo a `44.1 kHz`, el control de volumen por `ADC_IN0`, el arranque autónomo de la placa en **~8 segundos**, los indicadores físicos en la DE1-SoC (`HEX3..HEX0` y `LEDR`) y la salida de video VGA tanto por lectura de memoria (`sw/tests/leer_vga.c`) como directamente en monitor externo.

![Inicio de player_v4 con driver de botones](docs/evidencias/assets/player_inicio_con_driver.jpeg)
*Figura 10. Carga del driver de botones e inicio de `player_v4` leyendo metadatos y frecuencias mixtas (`8`, `16` y `44.1 kHz`).*

![Reproducción secuencial de pistas](docs/evidencias/assets/player_reproduccion_pistas_prueba.jpeg)
*Figura 11. Reproducción continua a través de múltiples pistas WAV con remuestreo y lectura de metadatos RIFF `LIST/INFO`.*

![Verificación de arranque automático y lectura de memoria VGA](docs/evidencias/assets/arranque_auto_y_lectura_vga.jpeg)
*Figura 12. Estado tras arranque automático: proceso `player_v4` activo, FPGA en `user mode`, reproducción de pista real, volcado de la memoria de caracteres VGA con `./leer_vga` y sumas `md5sum` de los binarios.*

![Montaje físico en la DE1-SoC en ejecución](docs/evidencias/assets/Fpga_test.jpeg)
*Figura 13. Tarjeta DE1-SoC en operación durante la reproducción: displays de 7 segmentos `HEX3..HEX0` mostrando el tiempo transcurrido (`02:42`), `HEX4..HEX5` apagados, `LEDR0` activo en modo PLAY y salida VGA conectada.*

![Interfaz gráfica VGA en monitor externo](docs/evidencias/assets/VGA_test.jpeg)
*Figura 14. Validación visual de la interfaz VGA en monitor externo mostrando número de pista, metadatos (título, artista, álbum), tiempo transcurrido/duración, estado, filtro activo, volumen y guía de botones `KEY0..KEY3`.*

### 5. Video demostrativo

- **[Video demostrativo del reproductor en funcionamiento (MP4)](docs/evidencias/assets/Video_demostrativo.mp4)** — demostración en hardware real sobre la DE1-SoC con reproducción de audio, controles físicos, cambio de filtros y visualización del sistema.

---

## Documentación adicional

- [Diseño detallado del sistema (partición HW/SW, FSM del reproductor y cronograma del FIR)](docs/diseno_sistema.md)
- [Recursos, potencia y análisis de temporización](docs/recursos_y_potencia.md)
- [Mediciones de latencia detalladas](docs/latencias.md) y [logs originales](docs/evidencias/)
- [Hardware y compilación del SoC](hw/README.md)
- [Configuración del arranque automático](sw/scripts/README.md)
- [Notas del reproductor V4](sw/README_v4.md)
