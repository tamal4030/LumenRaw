# Processing

Reserved for image processing. Phase 0 inspects the device without capturing photos or dispatching shaders.

Future capture modes should produce a common linear image description, with explicit color space, precision, crop and tile bounds. Keep mode selection independent of the HEIC, JPEG, 16-bit lossless TIFF and Linear DNG writers. Preserve original Bayer data separately whenever available.

Budget tiles and temporary surfaces against live process headroom and thermal pressure. Keep any estimated file size inline. Never require a file-size confirmation.
