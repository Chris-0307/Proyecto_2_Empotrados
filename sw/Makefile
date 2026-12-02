# Compilador cruzado para ARM (arquitectura del HPS en la DE1-SoC)
CC = arm-linux-gnueabihf-gcc
# -O2: optimizacion; -Wall -Wextra: advertencias; -static: binario autocontenido sin depender de libc de la placa
CFLAGS = -O2 -Wall -Wextra -static

# Compila player.c en el ejecutable ARM 'player' (en la placa suele copiarse como player_v4)
player: player.c
	$(CC) $(CFLAGS) $< -o $@

# Elimina el ejecutable generado
clean:
	rm -f player
