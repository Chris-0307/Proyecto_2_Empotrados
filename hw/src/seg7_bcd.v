// =============================================================================
// Modulo: seg7_bcd
// Descripcion:
//   Decodificador combinacional de BCD (4 bits) a display de 7 segmentos para
//   la tarjeta DE1-SoC.
//
// Convenciones de hardware:
//   - Los displays HEX de la DE1-SoC son de anodo comun (activos en bajo):
//     '0' enciende el segmento y '1' lo apaga.
//   - Mapeo de bits en la salida `seg`: {g, f, e, d, c, b, a} = seg[6:0].
//   - Valores fuera del rango BCD valido (10..15) apagan todos los segmentos.
// =============================================================================
module seg7_bcd (
	input		[3:0]	bcd,	// Digito BCD de entrada (0..9; 10..15 = apagado)
	output reg	[6:0]	seg		// Segmentos activos en bajo: {g, f, e, d, c, b, a}
);

always @(*) begin
	case (bcd)
		//                    gfedcba
		4'd0:		seg = 7'b1000000;	// 0
		4'd1:		seg = 7'b1111001;	// 1
		4'd2:		seg = 7'b0100100;	// 2
		4'd3:		seg = 7'b0110000;	// 3
		4'd4:		seg = 7'b0011001;	// 4
		4'd5:		seg = 7'b0010010;	// 5
		4'd6:		seg = 7'b0000010;	// 6
		4'd7:		seg = 7'b1111000;	// 7
		4'd8:		seg = 7'b0000000;	// 8
		4'd9:		seg = 7'b0010000;	// 9
		default:	seg = 7'b1111111;	// Display apagado
	endcase
end

endmodule
