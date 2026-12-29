# Still processing

The camera hands off an immutable CapturedStill. StillDeveloping returns a cropped, sensor-oriented 16-bit CGImage tagged Display P3. RawDeveloper reads per-shot DNG calibration and uses the two Metal kernels in Metal/Demosaic.metal. PhotoExporting owns file formats and album delivery. TIFF takes the master directly. Native DNG bypasses rendering. ReviewDecoder only operates on the selected Photos original.

SensorLayout maps the centered open gate from DNG ActiveArea into the delivered buffer. Metal receives the gate origin pointer with the original row stride. The DNG CFA and black level repeat shift together by the gate inset. SensorSamples excludes both masked borders and stride padding. The first nonzero gate sample selects the matching DNG strip or tile using the DNG gate offset, including for trimmed buffers. SOF3 prediction traverses preceding codes without comparing border pixels. On the measured bgg4 and rgg4 formats, a 14-bit sample range above 4095 paired with a 12-bit DNG white level selects a two-bit shift even when the low bits are populated. Other layouts use exact reference pairs or verifiable word padding.

The DNG white level defines the exposure scale. Separate measured clipping codes of 3576 and 3712 define the upper ends of the Wide and Ultra Wide saturation ramps in 12-bit DNG space. Natural and Flat share that protection. Natural adds a black-anchored toe, an earlier highlight shoulder and up to 7% vibrance without local tone mapping. Flat preserves linear midtones before the display transfer.

Linear P3 statistics sample every fifteenth pixel on each axis before the shoulder, alternating the CFA phase. The native DNG path samples complete CFA cells separately for diagnostics. A diagnostic failure never blocks the native save.

Keep future capture strategies behind StillCapturing. Bound every surface by actual process headroom and the texture edge limit. Preserve absolute sensor parity when introducing tiles.
