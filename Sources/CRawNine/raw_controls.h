#pragma once
#import <Foundation/Foundation.h>
#import <CoreImage/CoreImage.h>
static inline NSArray<NSString *> *rawControls(void){
    return @[@"baselineExposure",@"exposure",@"boostAmount",@"boostShadowAmount",
      @"localToneMapAmount",@"sharpnessAmount",@"detailAmount",@"contrastAmount",
      @"luminanceNoiseReductionAmount",@"colorNoiseReductionAmount",@"moireReductionAmount",
      @"gamutMappingEnabled",@"lensCorrectionEnabled",@"highlightRecoveryEnabled",@"despeckleAmount",
      @"extendedDynamicRangeAmount",@"shadowBias"];
}
static inline void zeroRawControls(CIRAWFilter *r) {
    for(NSString *key in rawControls()) [r setValue:@0 forKey:key];
    r.linearSpaceFilter=nil;
}
