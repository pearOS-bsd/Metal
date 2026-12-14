# Upstream code

| directory | project | version | licence | used by |
|---|---|---|---|---|
| `upstream/reef-msl/` | the Metal Shading Language front end of reef-src, https://github.com/pearOS-bsd/reef-src, `src/metal-msl/` (reconstructed there from the published cutefish-reef binaries) with its `LICENSE` and `NOTICE` | commit `68133acb26b2e57b21c1d0ec68a82c64e6a18f82`, unchanged | BSD-3-Clause, Copyright 2026 Reion Wong (`upstream/reef-msl/LICENSE`; the headers in `include/` carry no licence line, they are part of the same BSD-3-Clause work) | `compiler/` (`pear-msl`) |

The files are unchanged, so `compiler/build-bsd.sh` builds them where they are.  A change for pearOS goes into a copy under `compiler/` marked `Modified for pearOS`, or upstream in reef-src; refresh this directory by copying `src/metal-msl/` again and updating the commit above.
