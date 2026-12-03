.. meta::
    :description: How to build legacy BIOS boot support into GPT-partitioned AMD64 images.


.. _how-to-enable-bios-boot:

Support legacy BIOS boot in GPT-partitioned images
==================================================

If you're crafting a BIOS-only image or want a fallback for UEFI, you can build legacy
BIOS boot support into your image. No action is needed to add this support into images
partitioned with the MBR schema. But, for images partitioned with the GPT schema, you
must add a BIOS boot partition to store GRUB in.


Add a BIOS boot partition
-------------------------

Add a 2-mebibyte BIOS boot partition to the image's ``structure`` key, declared as
follows:

.. code-block:: yaml
    :caption: imagecraft.yaml
    :emphasize-lines: 5-7

    volumes:
      pc:
        schema: gpt
        structure:
          - name: biosboot
            type: 21686148-6449-6E6F-744E-656564454649
            size: 2M
          - name: rootfs
            type: 0FC63DAF-8483-4772-8E79-3D69D8477DE4
            filesystem: ext4
            filesystem-label: writable
            role: system-data
            size: 3G

For this to work, the root partition must have an ``ext3`` or ``ext4`` file system like
the ``rootfs`` partition in the previous example.

If you omit an EFI System Partition from the ``structure`` key, Imagecraft installs only
the BIOS boot loader.


Add boot loader packages
------------------------

Alongside the grub2-common and kernel packages, install the grub-pc-bin package with
the ``overlay-packages`` key:

.. code-block:: yaml
    :caption: imagecraft.yaml

    parts:
      bootloader:
        plugin: nil
        after: [rootfs]
        overlay-packages:
          - grub2-common
          - grub-pc-bin
          - linux-image-generic

If your image also has an EFI System Partition, you'll also need to install the
shim-signed and grub-efi-amd64 packages here.


Perform a test boot
-------------------

Pack your image so you can perform a test boot:

.. code-block:: bash

    imagecraft pack

To verify that the image boots in legacy BIOS mode, run it with QEMU and the default
SeaBIOS firmware. Do not pass UEFI firmware drives:

.. code-block:: bash

    qemu-system-x86_64 \
      -accel kvm -accel tcg,thread=multi \
      -nographic \
      -m 1G \
      -drive file=pc.img,format=raw,index=0,if=virtio
