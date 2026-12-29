#import "../App/LumenRaw-Bridging-Header.h"

NSString *LRSetExposure(AVCaptureDevice *device, BOOL automatic,
                        CMTime duration, float iso, CMTime frame, float bias, BOOL setBias,
                        void (^completion)(CMTime)) {
    @try {
        // Widen before lengthening the shutter. Narrow only after switching
        // back to a shorter shutter or continuous AE. AVFoundation can
        // change both bounds itself during a custom mode transition.
        if (CMTimeCompare(device.activeVideoMaxFrameDuration, frame) < 0) {
            device.activeVideoMaxFrameDuration = frame;
        }
        if (CMTimeCompare(device.activeVideoMinFrameDuration, frame) > 0) {
            device.activeVideoMinFrameDuration = frame;
        }
        if (automatic) {
            if (device.exposureMode != AVCaptureExposureModeContinuousAutoExposure) {
                device.exposureMode = AVCaptureExposureModeContinuousAutoExposure;
            }
        } else {
            [device setExposureModeCustomWithDuration:duration ISO:iso completionHandler:completion];
        }
        // Re-read after mode changes. Keep min <= max at every setter.
        if (CMTimeCompare(device.activeVideoMaxFrameDuration, frame) < 0) {
            device.activeVideoMaxFrameDuration = frame;
        }
        if (CMTimeCompare(device.activeVideoMinFrameDuration, frame) != 0) {
            device.activeVideoMinFrameDuration = frame;
        }
        if (CMTimeCompare(device.activeVideoMaxFrameDuration, frame) != 0) {
            device.activeVideoMaxFrameDuration = frame;
        }
        if (setBias && automatic) {
            [device setExposureTargetBias:bias completionHandler:completion];
        } else if (setBias) {
            [device setExposureTargetBias:bias completionHandler:nil];
        } else if (automatic) {
            completion(kCMTimeInvalid);
        }
        return nil;
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"%@ | %@", exception.name, exception.reason];
    }
}

#import <mach/mach.h>

uint64_t LRProcessFootprint(void) {
    task_vm_info_data_t vm = {0};
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    kern_return_t result = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &n);
    return result == KERN_SUCCESS ? vm.phys_footprint : 0;
}
