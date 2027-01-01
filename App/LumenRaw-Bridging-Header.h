#import <AVFoundation/AVFoundation.h>
#import "../Diagnostics/CrashSignals.h"
#include "../Diagnostics/ReadoutEdge.h"
#include "../Docs/Codex/SharedABI/LumenRawABI.h"
#include "../Processing/CheckpointCRC.h"
#include "../Export/ToneColor.h"

NS_ASSUME_NONNULL_BEGIN
uint64_t LRProcessFootprint(void);
void LRReleaseExportMemory(void);
void LRUSBLine(NSString *line);
NSString * _Nullable LRSlowVideo(AVCaptureDevice *device, CMTime frame);
NSString * _Nullable LRSetVideoOutput(AVCaptureVideoDataOutput *output, OSType code, BOOL discardLate);
// A nil result means success. No exception is allowed to unwind a Swift frame.
NSString * _Nullable LRSetExposure(AVCaptureDevice *device, BOOL automatic,
    CMTime duration, float iso, CMTime frame, float bias, BOOL setBias,
    void (^completion)(CMTime));
NS_ASSUME_NONNULL_END
