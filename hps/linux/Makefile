obj-m += endgame_rf_capture.o endgame_rf_dma.o endgame_audio_return.o endgame_analog_dma.o endgame_dma.o
ccflags-y += -Werror
KDIR ?= /lib/modules/$(shell uname -r)/build
all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) W=1 modules
