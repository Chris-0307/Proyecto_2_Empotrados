/*
 * Driver de kernel para los botones fisicos KEY0..KEY3 de la DE1-SoC.
 * Atiende la interrupcion (IRQ) del PIO de botones en la FPGA y expone
 * el dispositivo de caracter /dev/fpga_buttons para que player.c lea
 * las pulsaciones desde espacio de usuario sin hacer polling del hardware.
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/init.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/of.h>
#include <linux/of_irq.h>
#include <linux/fs.h>
#include <linux/miscdevice.h>
#include <linux/uaccess.h>
#include <linux/wait.h>
#include <linux/poll.h>
#include <linux/spinlock.h>
#include <linux/sched.h>

/* Direccion fisica del PIO de botones (LW_BASE 0xFF200000 + offset 0x50) y sus registros. */
#define BUTTONS_BASE 0xFF200050
#define IRQ_MASK     0x08  /* Registro de mascara de interrupciones (bits 0..3 = KEY0..KEY3) */
#define EDGE_CAPTURE 0x0C  /* Registro de captura de flancos (indica que boton se presiono) */

static void __iomem *buttons;    /* Puntero virtual mapeado con ioremap() al PIO de botones */
static unsigned int irq_number;  /* Numero de IRQ virtual asignado por el kernel Linux */
static unsigned int evento;      /* Mascara acumulada de botones presionados pendientes de leer */

static DECLARE_WAIT_QUEUE_HEAD(cola); /* Cola de espera para procesos bloqueados en read/poll */
static DEFINE_SPINLOCK(lock);         /* Candado para proteger 'evento' entre la ISR y read() */

/*
 * Manejador de interrupcion (ISR): se ejecuta automaticamente cuando se presiona
 * cualquiera de los botones KEY0..KEY3 en la placa.
 */
static irqreturn_t buttons_irq(int irq, void *dev_id)
{
    unsigned int valor;

    /* Leer que botones dispararon flanco (bits 0..3) */
    valor = readl(buttons + EDGE_CAPTURE) & 0xF;

    if (valor == 0)
        return IRQ_NONE;

    /* Limpiar la interrupcion escribiendo 1 en los bits capturados y hacer lectura de barrera */
    writel(valor, buttons + EDGE_CAPTURE);
    readl(buttons + EDGE_CAPTURE);

    /* Acumular la mascara de botones presionados de forma segura (spinlock) */
    spin_lock(&lock);
    evento |= valor;
    spin_unlock(&lock);

    /* Despertar a cualquier proceso que este esperando en read() o poll() */
    wake_up_interruptible(&cola);

    return IRQ_HANDLED;
}

/*
 * Operacion read() sobre /dev/fpga_buttons (invocada por buttons() en player.c).
 * Entrega 1 byte con la mascara de botones presionados y limpia 'evento'.
 * Como player.c abre el archivo con O_NONBLOCK, si no hay evento retorna -EAGAIN
 * de inmediato en lugar de bloquear el hilo de audio.
 */
static ssize_t buttons_read(struct file *file, char __user *buf,
                            size_t count, loff_t *offset)
{
    unsigned char valor;
    unsigned long flags;
    int ret;

    if (count == 0)
        return 0;

    while (1) {
        /* Tomar 'evento' y ponerlo en 0 deshabilitando IRQs localmente para evitar condiciones de carrera */
        spin_lock_irqsave(&lock, flags);

        valor = evento;
        evento = 0;

        spin_unlock_irqrestore(&lock, flags);

        if (valor != 0)
            break;

        /* En modo no bloqueante (O_NONBLOCK), avisar que no hay datos sin esperar */
        if (file->f_flags & O_NONBLOCK)
            return -EAGAIN;

        /* En modo bloqueante, dormir hasta que buttons_irq() registre un evento */
        ret = wait_event_interruptible(cola,
                                      ACCESS_ONCE(evento) != 0);

        if (ret)
            return ret;
    }

    /* Copiar el byte de mascara del espacio de kernel al buffer de espacio de usuario */
    if (copy_to_user(buf, &valor, 1))
        return -EFAULT;

    return 1;
}

/*
 * Operacion poll()/select(): permite a programas de usuario consultar si hay
 * eventos de botones disponibles sin consumirlos todavia.
 */
static unsigned int buttons_poll(struct file *file,
                                 poll_table *wait)
{
    poll_wait(file, &cola, wait);

    if (ACCESS_ONCE(evento) != 0)
        return POLLIN | POLLRDNORM;

    return 0;
}

/* Tabla de operaciones del archivo de dispositivo /dev/fpga_buttons. */
static const struct file_operations buttons_fops = {
    .owner = THIS_MODULE,
    .read = buttons_read,
    .poll = buttons_poll
};

/* Registro como 'misc device': crea automaticamente /dev/fpga_buttons al cargar el modulo. */
static struct miscdevice buttons_dev = {
    .minor = MISC_DYNAMIC_MINOR,
    .name = "fpga_buttons",
    .fops = &buttons_fops
};

/*
 * Funcion de inicializacion del modulo (se ejecuta al correr 'insmod buttons.ko'):
 * 1) Mapea los registros del PIO de botones en espacio virtual del kernel.
 * 2) Resuelve la IRQ en el GIC del ARM Cortex-A9 y registra buttons_irq().
 * 3) Crea /dev/fpga_buttons y habilita las interrupciones de KEY0..KEY3.
 */
static int __init buttons_init(void)
{
    struct device_node *gic;
    /* Descriptor GIC: tipo 0 (SPI), numero 41 (IRQ 73 = FPGA-to-HPS IRQ 1 de Pushbuttons), nivel alto (4) */
    unsigned int irq_spec[3] = {0, 41, 4};
    int ret;

    /* Mapear los 16 bytes de registros del PIO de botones (0xFF200050) */
    buttons = ioremap(BUTTONS_BASE, 16);

    if (!buttons)
        return -ENOMEM;

    /* Deshabilitar interrupciones y limpiar flancos pendientes mientras configuramos */
    writel(0, buttons + IRQ_MASK);
    writel(0xF, buttons + EDGE_CAPTURE);

    /* Buscar el controlador de interrupciones (GIC) en el Device Tree del ARM */
    gic = of_find_compatible_node(NULL, NULL,
                                  "arm,cortex-a9-gic");

    if (!gic) {
        ret = -ENODEV;
        goto error_map;
    }

    /* Traducir la especificacion hardware del GIC al numero de IRQ interno de Linux */
    irq_number = irq_create_of_mapping(gic, irq_spec, 3);
    of_node_put(gic);

    if (!irq_number) {
        ret = -EINVAL;
        goto error_map;
    }

    /* Conectar nuestra ISR (buttons_irq) a la linea de interrupcion */
    ret = request_irq(irq_number, buttons_irq,
                      IRQF_TRIGGER_HIGH,
                      "fpga_buttons", &buttons_dev);

    if (ret)
        goto error_map;

    /* Registrar el dispositivo /dev/fpga_buttons */
    ret = misc_register(&buttons_dev);

    if (ret)
        goto error_irq;

    /* Habilitar interrupciones de los cuatro botones (bits 0..3) */
    writel(0xF, buttons + IRQ_MASK);

    printk(KERN_INFO "Driver de botones iniciado, IRQ %u\n",
           irq_number);

    return 0;

error_irq:
    free_irq(irq_number, &buttons_dev);

error_map:
    iounmap(buttons);
    return ret;
}

/*
 * Funcion de salida del modulo (se ejecuta al correr 'rmmod buttons'):
 * deshabilita las interrupciones en el PIO, libera la IRQ, elimina /dev/fpga_buttons
 * y desmapea la memoria de registros.
 */
static void __exit buttons_exit(void)
{
    writel(0, buttons + IRQ_MASK);
    writel(0xF, buttons + EDGE_CAPTURE);
    readl(buttons + EDGE_CAPTURE);

    free_irq(irq_number, &buttons_dev);
    misc_deregister(&buttons_dev);
    iounmap(buttons);

    printk(KERN_INFO "Driver de botones eliminado\n");
}

module_init(buttons_init);
module_exit(buttons_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Driver de interrupciones para botones DE1-SoC");