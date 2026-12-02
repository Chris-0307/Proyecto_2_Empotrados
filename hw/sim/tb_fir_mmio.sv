`timescale 1ns/1ps

// =============================================================================
// Modulo: tb_fir_mmio (Testbench)
// Descripcion:
//   Banco de pruebas funcional para el envoltorio Avalon-MM estereo `fir_mmio`.
//   Verifica el mapa de registros (CONTROL=0, STATUS=1, DATA_IN=2, DATA_OUT=3),
//   el procesamiento paralelo de ambos canales y el reinicio por software.
//
// Pruebas ejecutadas:
//   1. Estado inicial tras reset (STATUS == 1: ready=1, valid=0).
//   2. Escritura estereo en DATA_IN y transicion a ocupado (STATUS == 0).
//   3. Espera por polling de valid (STATUS[1]) y comprobacion de DATA_OUT:
//      con h[0] = 0x0007 (7 en Q1.15), L=+32767 -> +6 (0x0006) y
//      R=-32768 -> -7 (0xFFF9), resultado esperado = 32'hFFF90006.
//   4. Liberacion automatica al leer DATA_OUT (STATUS vuelve a 1).
//   5. Soft-reset via CONTROL[0] = 1: confirma limpieza del historial
//      enviando 0 y comprobando que la salida sea 0.
//
// Nota de ejecucion:
//   Ejecutar desde la raiz del repositorio para que $readmemh dentro de
//   `fir_core` encuentre "hw/ip/audio_dsp/fir_coeffs.mem".
// =============================================================================
module tb_fir_mmio;

    // Senales de bus Avalon-MM hacia el DUT
    logic clk = 0;
    logic reset_n = 0;

    logic [1:0] address = 0;
    logic read = 0;
    logic write = 0;

    logic [31:0] writedata = 0;
    logic [31:0] readdata;

    // Reloj de 100 MHz (periodo 10 ns)
    always #5 clk = ~clk;

    // Instancia del dispositivo bajo prueba (DUT)
    fir_mmio dut (
        .clk(clk),
        .reset_n(reset_n),
        .address(address),
        .read(read),
        .write(write),
        .writedata(writedata),
        .readdata(readdata)
    );

    // Transaccion de escritura Avalon-MM de 1 ciclo (0 estados de espera)
    task escribir(input [1:0] dir, input [31:0] dato);
        @(negedge clk);
        address = dir;
        writedata = dato;
        write = 1;

        @(negedge clk);
        write = 0;
    endtask

    // Transaccion de lectura Avalon-MM de 1 ciclo (latencia de lectura 0)
    task leer(input [1:0] dir, output [31:0] dato);
        @(negedge clk);
        address = dir;
        read = 1;

        @(posedge clk);
        dato = readdata;

        @(negedge clk);
        read = 0;
    endtask

    logic [31:0] estado;
    logic [31:0] resultado;

    initial begin
        // 1. Liberar reset y comprobar STATUS inicial (ready=1, valid=0)
        #20;
        reset_n = 1;

        leer(1, estado);

        if (estado != 1)
            $fatal(1, "ERROR: filtro no disponible");

        $display("PASS: registro STATUS inicial");

        // 2. Escribir muestra estereo en DATA_IN (dir 2):
        //    Canal izquierdo [15:0] = +32767 (0x7FFF)
        //    Canal derecho  [31:16] = -32768 (0x8000)
        escribir(2, 32'h80007FFF);

        // El filtro debe estar ocupado (ready=0, valid=0) durante los ciclos MAC
        leer(1, estado);

        if (estado != 0)
            $fatal(1, "ERROR: estado ocupado");

        $display("PASS: filtro ocupado");

        // 3. Esperar mediante polling hasta que STATUS[1] (valid) se active
        while (!estado[1])
            leer(1, estado);

        // Leer DATA_OUT (dir 3) y verificar ambos canales empaquetados
        leer(3, resultado);

        $display("Canal izquierdo: %0d",
                 $signed(resultado[15:0]));

        $display("Canal derecho: %0d",
                 $signed(resultado[31:16]));

        // Con historial en cero y h[0]=7: (32767*7)>>>15 = 6, (-32768*7)>>>15 = -7
        if (resultado != 32'hFFF90006)
            $fatal(1, "ERROR: resultado incorrecto");

        $display("PASS: procesamiento estereo");

        // 4. Al leer DATA_OUT, ambos nucleos deben volver a IDLE (ready=1)
        leer(1, estado);

        if (estado != 1)
            $fatal(1, "ERROR: filtro no disponible");

        // 5. Aplicar soft-reset via CONTROL (dir 0, bit 0 = 1)
        escribir(0, 1);

        leer(1, estado);

        if (estado != 1)
            $fatal(1, "ERROR: reinicio del filtro");

        // Enviar muestra cero: si el historial se borro correctamente, salida == 0
        escribir(2, 0);

        leer(1, estado);

        while (!estado[1])
            leer(1, estado);

        leer(3, resultado);

        if (resultado != 0)
            $fatal(1, "ERROR: historial no reiniciado");

        $display("PASS: registro CONTROL");
        $display("PASS: tb_fir_mmio");

        $finish;
    end

    // Watchdog: evita bloqueo indefinido si nunca se activa valid
    initial begin
        #100000;
        $fatal(1, "ERROR: timeout");
    end

endmodule