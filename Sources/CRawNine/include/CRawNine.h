#pragma once
#import <CoreImage/CoreImage.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
typedef NS_ENUM(NSInteger, DLDecodeStatus) {
    DLDecodeStatusSuccess, DLDecodeStatusInvalidSource, DLDecodeStatusDecoderUnavailable,
    DLDecodeStatusControlsRejected, DLDecodeStatusDimensionMismatch, DLDecodeStatusBadPixels,
    DLDecodeStatusNoMemory, DLDecodeStatusRenderFailure
};

DLDecodeStatus DLDecodeRAW9(NSURL *source, CIContext *context, CGColorSpaceRef space,
                            void *pixels, size_t capacity, size_t width, size_t height);
uint64_t DLAvailableBytes(void);
NS_ASSUME_NONNULL_END
