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

// Only lengthen the frame period. Never re-meter during a stack.
NSString *LRSlowVideo(AVCaptureDevice *device, CMTime frame) {
    @try {
        device.activeVideoMaxFrameDuration = frame;
        device.activeVideoMinFrameDuration = frame;
        return nil;
    } @catch (NSException *exception) {
        return exception.reason ?: @"Frame duration rejected";
    }
}

#import <mach/mach.h>
#import <malloc/malloc.h>

// Return freed ImageIO/codec allocations to the OS after the export pool
// drains. This does not discard live buffers or alter footprint accounting.
void LRReleaseExportMemory(void) {
    malloc_zone_pressure_relief(NULL, 0);
}

uint64_t LRProcessFootprint(void) {
    task_vm_info_data_t vm = {0};
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    kern_return_t result = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &n);
    return result == KERN_SUCCESS ? vm.phys_footprint : 0;
}

// A format advertised before the device lock can disappear on interruption.
// Objective-C exceptions from videoSettings must never cross a Swift frame.
NSString *LRSetVideoOutput(AVCaptureVideoDataOutput *output, OSType code, BOOL discardLate) {
    @try {
        // Only the viewfinder discards late frames. Let the ISP downscale
        // that pool. Stream measurements and blends always use the full gate.
        if (output.automaticallyConfiguresOutputBufferDimensions) {
            output.automaticallyConfiguresOutputBufferDimensions = NO;
        }
        if (output.deliversPreviewSizedOutputBuffers != discardLate) {
            @try {
                output.deliversPreviewSizedOutputBuffers = discardLate;
            } @catch (NSException *exception) {
                if (!discardLate) { @throw; }
                NSLog(@"Preview scaling unavailable, using full gate | %@", exception.reason);
                output.deliversPreviewSizedOutputBuffers = NO;
            }
        }
        output.alwaysDiscardsLateVideoFrames = discardLate;
        output.videoSettings = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(code),
            (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
        };
        return nil;
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"Video format rejected | %@", exception.reason];
    }
}

// Keep Darwin's mutable stdout global on the C side of the Swift 6 bridge.
#include <stdio.h>
void LRUSBLine(NSString *line) {
    puts(line.UTF8String);
    fflush(stdout);
}
