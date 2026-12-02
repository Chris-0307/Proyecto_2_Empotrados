# Modulos del kernel a compilar (genera test_module.ko y buttons.ko)
obj-m += test_module.o
obj-m += buttons.o

# Ruta al arbol de fuentes del kernel exacto que corre en el HPS de la DE1-SoC
KDIR = $(HOME)/empotrados/kernel-de1/linux-socfpga-507abb469931ebf60cc12b48dbd13611c11d2af3

# Invoca el sistema Kbuild del kernel (-C KDIR) para compilar los modulos de esta carpeta (M=CURDIR) para ARM
all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) ARCH=arm modules

# Limpia los archivos intermedios (.o, .ko, .mod.c, etc.) generados por Kbuild
clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean