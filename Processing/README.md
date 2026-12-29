# Still processing

The camera hands off an immutable CapturedStill. StillDeveloping returns a cropped, sensor-oriented CIImage tagged with its working space. RawDeveloper uses per-shot DNG calibration and the two Metal kernels in Metal/Demosaic.metal. PhotoExporting owns file formats and album delivery. The untouched sensor resource stays separate from the rendered branch. ReviewDecoder only operates on the selected Photos original.

Keep future capture strategies behind StillCapturing. Bound every surface by actual process headroom and the texture edge limit. Preserve absolute sensor parity when introducing tiles.
