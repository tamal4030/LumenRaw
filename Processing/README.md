# Still processing

The camera hands off an immutable CapturedStill. StillDeveloping returns a cropped, sensor-oriented 16-bit CGImage tagged Display P3. RawDeveloper reads per-shot DNG calibration and uses the two Metal kernels in Metal/Demosaic.metal. PhotoExporting owns file formats and album delivery. TIFF takes the master directly. Native DNG bypasses rendering. ReviewDecoder only operates on the selected Photos original.

SensorLayout maps the centered open gate from DNG ActiveArea into the delivered buffer. Metal receives the gate origin pointer with the original row stride. The DNG CFA and black level repeat shift together by the gate inset. SensorSamples excludes both masked borders and stride padding. When the buffer and DNG share an origin, the first uncompressed or lossless JPEG codes establish the buffer-to-DNG scale. Other layouts use the occupied bits and word padding. An inconsistent reference stops rendering. Linear P3 statistics sample every fifteenth pixel on each axis before the shoulder, alternating the CFA phase. The native DNG path samples complete CFA cells separately for diagnostics. A diagnostic failure never blocks the native save.

Keep future capture strategies behind StillCapturing. Bound every surface by actual process headroom and the texture edge limit. Preserve absolute sensor parity when introducing tiles.
