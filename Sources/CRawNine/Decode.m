#import "CRawNine.h"
#import "raw_controls.h"
#import "row_order.h"
#import "validate_rgba.h"
#import <TargetConditionals.h>
#import <mach/mach.h>
#if TARGET_OS_IOS
#import <os/proc.h>
#endif

static int rowOrder(CIContext *context,CGColorSpaceRef space) {
    const CGFloat colors[4][3]={{-.125,.25,1.25},{.375,1.5,.125},{1.75,.5,-.25},{.75,-.125,.25}};
    CIImage *target=CIImage.emptyImage;
    for(int i=0;i<4;i++) {
        CIColor *value=[CIColor colorWithRed:colors[i][0] green:colors[i][1] blue:colors[i][2] alpha:1 colorSpace:space];
        CIImage *pixel=[[CIImage imageWithColor:value] imageByCroppingToRect:CGRectMake(i%2,64+i/2,1,1)];
        target=[pixel imageByCompositingOverImage:target];
    }
    float rendered[16];
    memset(rendered,0xff,sizeof(rendered));
    [context render:target toBitmap:rendered rowBytes:32 bounds:CGRectMake(0,64,2,2) format:kCIFormatRGBAf colorSpace:space];
    return classify_rows(rendered);
}

// The caller owns exactly one top-left RGBA16F mapping. CI renders 64 rows at
// a time into FP32. Signed and super-white values pass through unchanged.
DLDecodeStatus DLDecodeRAW9(NSURL *source, CIContext *context, CGColorSpaceRef space,
                            void *pixels, size_t capacity, size_t width, size_t height) {
    if (!source.isFileURL || !pixels || width < 4 || height < 4 ||
        width > 8192 || height > 8192 || width * height > 13000000 ||
        capacity != width * height * 8) return DLDecodeStatusInvalidSource;
    float *strip = NULL;
    @try {
        CIRAWFilter *filter = [CIRAWFilter filterWithImageURL:source];
        if (!filter) return DLDecodeStatusInvalidSource;
        CIRAWDecoderVersion version = CIRAWDecoderVersion9DNG;
        if (![filter.supportedDecoderVersions containsObject:version]) version = CIRAWDecoderVersion9;
        if (![filter.supportedDecoderVersions containsObject:version]) return DLDecodeStatusDecoderUnavailable;
        if (filter.nativeSize.width != width || filter.nativeSize.height != height)
            return DLDecodeStatusDimensionMismatch;
        filter.decoderVersion = version;
        filter.orientation = kCGImagePropertyOrientationUp;
        filter.scaleFactor = 1;
        filter.draftModeEnabled = NO;
        if (!isfinite(filter.shadowBias)) return DLDecodeStatusControlsRejected;
        zeroRawControls(filter);
        int flip = rowOrder(context,space);
        CIImage *image = filter.outputImage;
        if (!image || flip < 0) return DLDecodeStatusRenderFailure;
        if (![filter.decoderVersion isEqual:version] || filter.orientation != kCGImagePropertyOrientationUp ||
            filter.scaleFactor != 1 || filter.draftModeEnabled || filter.linearSpaceFilter ||
            filter.shadowBias != 0 || filter.isGamutMappingEnabled)
            return DLDecodeStatusControlsRejected;
        for (NSString *key in rawControls()) {
            NSNumber *v = [filter valueForKey:key];
            if (!v || v.doubleValue != 0) return DLDecodeStatusControlsRejected;
        }
        if (!CGRectEqualToRect(image.extent, CGRectMake(0,0,width,height)))
            return DLDecodeStatusDimensionMismatch;
        const size_t pitch = width * 4 * sizeof(float);
        strip = malloc(pitch * 64);
        if (!strip) return DLDecodeStatusNoMemory;
        RawRange range = raw_range();
        for (size_t y = 0; y < height; y += 64) @autoreleasepool {
            size_t rows = MIN(64, height-y);
            memset(strip,0xff,rows*pitch);
            [context render:image toBitmap:strip rowBytes:pitch bounds:CGRectMake(0,y,width,rows)
                     format:kCIFormatRGBAf colorSpace:space];
            if (raw_validate(strip,width*rows,&range) < width*rows*4 ||
                range.lo < -65504.f || range.hi > 65504.f) return DLDecodeStatusBadPixels;
            for (size_t j=0; j<rows; j++) {
                const float *row = strip + (flip ? rows-1-j : j) * width * 4;
#if defined(__aarch64__)
                float16_t *out = (float16_t *)pixels + (height-1-y-j) * width * 4;
                for (size_t i=0; i<width*4; i+=4)
                    vst1_f16(out+i,vcvt_f16_f32(vld1q_f32(row+i)));
#else
                _Float16 *out = (_Float16 *)pixels + (height-1-y-j) * width * 4;
                for (size_t i=0; i<width*4; i++) out[i]=(_Float16)row[i];
#endif
            }
        }
        return range.hi > range.lo ? DLDecodeStatusSuccess : DLDecodeStatusBadPixels;
    } @catch (NSException *exception) {
        return DLDecodeStatusRenderFailure;
    } @finally {
        free(strip);
    }
}

uint64_t DLAvailableBytes(void) {
#if TARGET_OS_IOS
    return os_proc_available_memory();
#else
    // Host estimate only. Never substitute it for iOS process headroom.
    mach_port_t host = mach_host_self();
    vm_statistics64_data_t stats = {0};
    mach_msg_type_number_t n = HOST_VM_INFO64_COUNT;
    kern_return_t rc = host_statistics64(host,HOST_VM_INFO64,(host_info64_t)&stats,&n);
    mach_port_deallocate(mach_task_self(),host);
    if (rc != KERN_SUCCESS) return 0;
    return ((uint64_t)stats.free_count+stats.inactive_count)*vm_page_size;
#endif
}
