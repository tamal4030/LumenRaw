#import <AVFoundation/AVFoundation.h>
#import "../Diagnostics/CrashSignals.h"

NS_ASSUME_NONNULL_BEGIN
// A nil result means success. No exception is allowed to unwind a Swift frame.
NSString * _Nullable LRSetExposure(AVCaptureDevice *device, BOOL automatic,
    CMTime duration, float iso, CMTime frame, float bias, BOOL setBias,
    void (^completion)(CMTime));
NS_ASSUME_NONNULL_END
