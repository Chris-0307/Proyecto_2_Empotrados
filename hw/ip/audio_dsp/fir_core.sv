// =============================================================================
// Modulo: fir_core
// Descripcion:
//   Nucleo de filtro FIR secuencial de un solo canal (mono) para audio PCM
//   de 16 bits con signo. Calcula la convolucion discreta:
//       y[n] = sum_{k=0}^{NUM_TAPS-1} ( x[n-k] * h[k] )
//
// Caracteristicas:
//   - Arquitectura: un unico multiplicador-acumulador (MAC) secuencial que
//     procesa 1 tap por ciclo de reloj para minimizar uso de bloques DSP.
//   - Formato numerico: muestras PCM signed de 16 bits; coeficientes en punto
//     fijo Q1.15 cargados desde archivo hexadecimal (.mem) via $readmemh.
//   - Escalado y saturacion: desplazamiento aritmetico >> 15 y saturacion
//     simetrica a [-32768, +32767] (sin wraparound).
//   - Protocolo: interfaz valid/ready con backpressure tanto en entrada como
//     en salida.
//   - Latencia: NUM_TAPS + 2 ciclos desde la captura en IDLE hasta presentar
//     out_valid en OUTPUT (33 ciclos para NUM_TAPS = 31).
//
// Parametros:
//   NUM_TAPS   - Numero de taps (coeficientes) del filtro (por defecto 31).
//   COEFF_FILE - Ruta al archivo .mem con los coeficientes Q1.15 en hex.
// =============================================================================

module fir_core #(
    parameter integer NUM_TAPS = 31,
    // Ruta relativa al directorio desde donde se ejecuta el simulador/sintesis.
    parameter COEFF_FILE = "hw/ip/audio_dsp/fir_coeffs.mem"
) (
    input  logic               clk,        // Reloj del sistema
    input  logic               rst_n,      // Reset asincrono activo en bajo

    // Interfaz de entrada (handshake valid/ready)
    input  logic               in_valid,   // 1 indica que in_sample es valida
    output logic               in_ready,   // 1 indica que el nucleo acepta una muestra
    input  logic signed [15:0] in_sample,  // Muestra PCM de entrada (16 bits con signo)

    // Interfaz de salida (handshake valid/ready)
    output logic               out_valid,  // 1 indica que out_sample esta lista
    input  logic               out_ready,  // 1 indica que el consumidor leyo la salida
    output logic signed [15:0] out_sample  // Muestra PCM filtrada (16 bits con signo)
);

    // Ancho minimo en bits para indexar 0 .. NUM_TAPS-1.
    localparam integer TAP_BITS = (NUM_TAPS > 1) ? $clog2(NUM_TAPS) : 1;

    // Maquina de estados del procesamiento por muestra:
    //   IDLE   -> espera in_valid y desplaza la linea de retardo
    //   MAC    -> acumula history[k] * coeffs[k] para k = 0 .. NUM_TAPS-1
    //   SCALE  -> escala Q1.15 (>>> 15) y satura a 16 bits con signo
    //   OUTPUT -> sostiene out_valid hasta recibir out_ready
    typedef enum logic [1:0] {
        IDLE,
        MAC,
        SCALE,
        OUTPUT
    } state_t;

    state_t state;

    logic signed [15:0] coeffs [0:NUM_TAPS-1];  // Tabla de coeficientes Q1.15
    logic signed [15:0] history [0:NUM_TAPS-1]; // Linea de retardo: history[0] = x[n]
    logic [TAP_BITS-1:0] tap_index;             // Indice del tap actual durante MAC

    // Acumulador de 40 bits: 32 bits por producto + 8 bits de guarda evitan
    // overflow al sumar hasta 256 productos de 16x16 bits (aqui 31 taps).
    logic signed [39:0] acc;
    logic signed [31:0] product;
    logic signed [39:0] scaled;

    integer i;

    // Carga inicial de los coeficientes del filtro desde el archivo .mem.
    initial begin
        $readmemh(COEFF_FILE, coeffs);
    end

    // Senales de handshake derivadas directamente del estado de la FSM.
    assign in_ready  = (state == IDLE);
    assign out_valid = (state == OUTPUT);

    // Multiplicacion combinacional del tap activo y escalado Q1.15.
    assign product = $signed(history[tap_index]) * $signed(coeffs[tap_index]);
    // Los coeficientes estan en Q1.15 (escala 2^15), por eso se desplaza 15 bits.
    assign scaled = acc >>> 15;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= IDLE;
            tap_index  <= '0;
            acc        <= '0;
            out_sample <= '0;
            for (i = 0; i < NUM_TAPS; i = i + 1)
                history[i] <= '0;
        end else begin
            case (state)
                IDLE: begin
                    if (in_valid) begin
                        // Desplazar la linea de retardo e insertar la muestra nueva en x[n].
                        for (i = NUM_TAPS-1; i > 0; i = i - 1)
                            history[i] <= history[i-1];
                        history[0] <= in_sample;

                        tap_index <= '0;
                        acc       <= '0;
                        state     <= MAC;
                    end
                end

                MAC: begin
                    // Acumulacion con extension de signo de 32 a 40 bits: sum(x[k] * h[k]).
                    acc <= acc + {{8{product[31]}}, product};

                    if (tap_index == NUM_TAPS-1)
                        state <= SCALE;
                    else
                        tap_index <= tap_index + 1'b1;
                end

                SCALE: begin
                    // Saturar el resultado escalado al rango PCM signed de 16 bits.
                    if (scaled > 40'sd32767)
                        out_sample <= 16'sh7FFF;
                    else if (scaled < -40'sd32768)
                        out_sample <= 16'sh8000;
                    else
                        out_sample <= scaled[15:0];

                    state <= OUTPUT;
                end

                OUTPUT: begin
                    // Mantener out_valid y out_sample estables hasta que el consumidor lea.
                    if (out_ready)
                        state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end
endmodule
