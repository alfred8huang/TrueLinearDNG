#pragma once
#include <math.h>
#include <stddef.h>

// Sensor-up CI coordinates. Validate a 2 x 2 extended-range target before capture.
static inline int classify_rows(const float *rgba) {
    const float expected[4][4]={
        {-.125f,.25f,1.25f,1},{.375f,1.5f,.125f,1},
        {1.75f,.5f,-.25f,1},{.75f,-.125f,.25f,1}};
    for(int flip=0;flip<=1;flip++){
        int valid=1;
        for(int i=0;i<4;i++)for(int c=0;c<4;c++){
            float v=rgba[4*i+c];
            if(!isfinite(v) || fabsf(v-expected[i^(flip*2)][c])>.001f) valid=0;
        }
        if(valid)return flip;
    }
    return -1;
}
