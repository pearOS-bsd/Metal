# pear-metal-gl: Metal on a GPU that gives only OpenGL

`pear-metal-gl` answers PearMetalDriver's socket (`../driver/pmw.h`) with OpenGL 4.3 in place of Vulkan.  It is meant for the virtio GPU of
a virtual machine without Venus (virgl).  Every Metal function is translated to GLSL by `../upstream/reef-metal-translator` (reef-src).
It is a probe, not part of the image: run it beside `pear-metal-helper` and point a program at it.

    sh gl/build-bsd.sh OUT                       # FreeBSD: llvm19 libglvnd mesa-libs libdrm, a darwinator checkout
    OUT/pear-metal-gl /var/run/pear-metal-gl.sock
    PEAR_METAL_SOCKET=/var/run/pear-metal-gl.sock ./tests/render source
    OUT/pear-metal-gl --coverage LIB.metallib -v  # which functions of a library translate and compile
    sh gl/smoke.sh OUT                           # CI: no GPU needed

QEMU looks at virgl's fences from a 10 ms timer, and also whenever the guest queues a virtio command.  While the helper waits for the GPU
a second context therefore clears one pixel and flushes every `PEAR_GL_KICK_US` (200) microseconds (virgl only; `PEAR_GL_KICK=0` turns it
off).  In the test VM a 64x64 `glFinish` goes from 11.3 ms to 4.4 ms, and the 400x300 glass command buffer from about 14 ms to 4.5-10 ms.

`PEAR_GL_STATS=1` prints the time of every command buffer (with the GPU's own), `PEAR_GL_TRACE=1` failed shaders, `PEAR_GL_DUMP=1` every GLSL.

Measured results and what is missing: pearOS-bsd/docs `development/WINDOWSERVER-MACHO.md`.
