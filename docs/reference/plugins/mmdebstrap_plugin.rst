.. meta::
    :description: Reference for the mmdebstrap plugin, which bootstraps a Debian root
                  file system.

.. _reference-mmdebstrap-plugin:

mmdebstrap plugin
=================

The mmdebstrap plugin sets up a Debian root file system using the
`mmdebstrap <https://manpages.ubuntu.com/manpages/resolute/en/man1/mmdebstrap.1.html>`_ command-line tool.

The plugin creates a minimal root file system with a customizable set
of additional packages.

Keys
----

This plugin provides the following unique keys.

mmdebstrap-suite
~~~~~~~~~~~~~~~~

**Type** string

The distribution suite to bootstrap (for example, ``noble``). If unset,
the suite in the build environment's ``/etc/os-release`` file is used.

mmdebstrap-variant
~~~~~~~~~~~~~~~~~~

**Type** string

**Default** "apt"

The package set to install. Valid values are ``extract``, ``custom``, ``essential``,
``apt``, ``required``, ``minbase``, ``buildd``, ``important``, ``debootstrap`` and
``standard``.

The variants section of the `mmdebstrap documentation
<https://manpages.ubuntu.com/manpages/resolute/en/man1/mmdebstrap.1.html>`_ contains more details.

mmdebstrap-packages
~~~~~~~~~~~~~~~~~~~

**Type** list of strings

Individual packages to install in the file system. These are installed in addition
to those set by ``mmdebstrap-variant``.

mmdebstrap-components
~~~~~~~~~~~~~~~~~~~~~

**Type** list of strings

Archive components to use while bootstrapping. Names are lowercase,
such as ``main``, ``universe``, ``restricted`` and ``multiverse``.

If this key is unset, ``mmdebstrap`` keeps its own default and only uses ``main``.
Set it when a package you list in ``mmdebstrap-packages`` is published in another
component. ``main`` is not implied, so include it when you still want packages from
``main``.

How it works
------------

During the build step, the plugin performs the following actions:

1. Runs ``mmdebstrap`` with the specified suite, variant, components and packages.
2. Removes files from ``/dev/*`` to avoid stalling final build.
3. Removes default sources configuration files (``/etc/apt/sources.list`` and
   ``/etc/apt/sources.list.d/*``) to allow for custom repository configuration.

The plugin selects the appropriate mirror for the target architecture:

- ``amd64`` and ``i386``: ``http://archive.ubuntu.com/ubuntu``
- Other architectures: ``http://ports.ubuntu.com/ubuntu-ports``


Examples
--------

The following snippet declares a part that creates an Ubuntu 24.04 LTS root
file system with curl installed:

.. code-block:: yaml

   parts:
     rootfs:
       plugin: mmdebstrap
       mmdebstrap-suite: noble
       mmdebstrap-packages: ["curl"]
       organize:
         '*': (overlay)/

``cowsay`` is published in ``universe``, so that component has to be listed.
``main`` is included as well, because setting this key replaces the default:

.. code-block:: yaml

   parts:
     rootfs:
       plugin: mmdebstrap
       mmdebstrap-suite: noble
       mmdebstrap-components: [main, universe]
       mmdebstrap-packages: ["cowsay"]
       organize:
         '*': (overlay)/

A minimal example that uses the build environment's suite:

.. code-block:: yaml

   parts:
     rootfs:
       plugin: mmdebstrap
       organize:
         '*': (overlay)/
