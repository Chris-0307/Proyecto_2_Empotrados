// =============================================================================
// Modulo: fir_mmio
// Descripcion:
//   Envoltorio esclavo Avalon-MM (32 bits, direccionamiento por palabra,
//   latencia de lectura 0) para filtrado FIR estereo en paralelo. Instancia
//   dos nucleos `fir_core` independientes (canal izquierdo y canal derecho)
//   sincronizados para aceptar y entregar pares estereo empaquetados.
//
// Mapa de registros (offset de palabra -> offset de byte desde base 0xFF205000):
//   0 (0x00) CONTROL  [W] : bit 0 = soft_reset. Escribir 1 genera un pulso de
//                           reset de 1 ciclo sobre ambos nucleos FIR, limpiando
//                           sus lineas de retardo (util al cambiar de pista).
//   1 (0x04) STATUS   [R] : bit 0 = ready (1 cuando ambos canales aceptan entrada
//                                   y el filtro no esta en reset).
//                           bit 1 = valid (1 cuando ambos canales tienen una
//                                   muestra filtrada lista en DATA_OUT).
//   2 (0x08) DATA_IN  [W] : [15:0]  = muestra canal izquierdo (PCM16 con signo).
//                           [31:16] = muestra canal derecho   (PCM16 con signo).
//                           La escritura solo se acepta si ready == 1.
//   3 (0x0C) DATA_OUT [R] : [15:0]  = salida filtrada canal izquierdo (PCM16).
//                           [31:16] = salida filtrada canal derecho   (PCM16).
//                           Leer este registro con valid == 1 consume la muestra
//                           y libera ambos nucleos para la siguiente operacion.
// =============================================================================

module fir_mmio (
    input  logic        clk,       // Reloj del bus Avalon-MM (100 MHz)
    input  logic        reset_n,   // Reset de hardware activo en bajo

    // Interfaz esclava Avalon-MM (direccionamiento en palabras de 32 bits)
    input  logic [1:0]  address,   // Seleccion de registro (0..3)
    input  logic        read,      // Solicitud de lectura
    input  logic        write,     // Solicitud de escritura
    input  logic [31:0] writedata, // Dato escrito desde el HPS
    output logic [31:0] readdata   // Dato leido hacia el HPS
);

    // Senales de handshake de los nucleos izquierdo (l) y derecho (r)
    logic ready_l, ready_r;
    logic valid_l, valid_r;

    // Muestras filtradas de cada canal (PCM16 con signo)
    logic signed [15:0] salida_l;
    logic signed [15:0] salida_r;

    // Senales de control interno sincronizadas para ambos canales
    logic entrada_valida;
    logic leer_salida;
    logic soft_reset;
    logic fir_reset_n;

    // Reset efectivo de los nucleos FIR: combina reset fisico y soft_reset.
    assign fir_reset_n = reset_n & ~soft_reset;

    // Dispara el filtrado estereo solo cuando se escribe DATA_IN (dir 2) y
    // ambos nucleos estan listos y fuera de reset.
    assign entrada_valida = write && address == 2 &&
                            ready_l && ready_r && fir_reset_n;

    // Confirma lectura al leer DATA_OUT (dir 3) con ambos canales validos,
    // devolviendo las FSM de los nucleos a IDLE.
    assign leer_salida = read && address == 3 &&
                         valid_l && valid_r;

    // Pulso de 1 ciclo para reiniciar los nucleos FIR al escribir bit 0 de CONTROL (dir 0).
    always_ff @(posedge clk or negedge reset_n) begin
        if (!reset_n)
            soft_reset <= 0;
        else
            soft_reset <= write && address == 0 && writedata[0];
    end

    // Nucleo FIR del canal izquierdo (bits bajos [15:0])
    fir_core filtro_l (
        .clk(clk),
        .rst_n(fir_reset_n),
        .in_valid(entrada_valida),
        .in_ready(ready_l),
        .in_sample(writedata[15:0]),
        .out_valid(valid_l),
        .out_ready(leer_salida),
        .out_sample(salida_l)
    );

    // Nucleo FIR del canal derecho (bits altos [31:16])
    fir_core filtro_r (
        .clk(clk),
        .rst_n(fir_reset_n),
        .in_valid(entrada_valida),
        .in_ready(ready_r),
        .in_sample(writedata[31:16]),
        .out_valid(valid_r),
        .out_ready(leer_salida),
        .out_sample(salida_r)
    );

    // Multiplexor combinacional de lectura de registros (latencia de lectura = 0)
    always_comb begin
        readdata = 0;

        case (address)
            // CONTROL (solo escritura; devuelve 0 al leer)
            0: readdata = 0;

            // STATUS: bit 0 = ready estereo, bit 1 = valid estereo
            1: begin
                readdata[0] = ready_l && ready_r && fir_reset_n;
                readdata[1] = valid_l && valid_r;
            end

            // DATA_OUT: {canal_derecho[15:0], canal_izquierdo[15:0]}
            3: readdata = {salida_r, salida_l};

            default: readdata = 0;
        endcase
    end

endmodule