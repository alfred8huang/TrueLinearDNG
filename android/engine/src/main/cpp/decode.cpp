// SPDX-License-Identifier: MIT
// This product includes DNG technology under license by Adobe.
#include "image.hpp"
#include "dng_host.h"
#include "dng_file_stream.h"
#include "dng_info.h"
#include "dng_negative.h"
#include "dng_image.h"
#include "dng_color_spec.h"
#include "dng_color_space.h"
#include "dng_camera_profile.h"
#include "dng_tag_types.h"
#include "dng_tag_values.h"
#include "dng_exceptions.h"
#include "dng_pixel_buffer.h"

namespace tl {
namespace {
// The vendored DNG SDK is built without its platform mutexes. Keep its
// global state serialized, including ICC reads, across all open sessions.
std::mutex sdk;
class LimitedAllocator final : public dng_memory_allocator {
public:
    dng_memory_block* Allocate(uint32 size) override {
        if (size > 224u*1024*1024) ThrowMemoryFull();
        return dng_memory_allocator::Allocate(size);
    }
};
std::vector<uint8_t> profile(const dng_color_space& cs) {
    uint32 size=0;
    const uint8* ptr=nullptr;
    require(cs.ICCProfile(size,ptr) && ptr && size>128,"Missing color profile");
    return {ptr,ptr+size};
}
}
std::vector<uint8_t> displayProfile() {
    std::lock_guard<std::mutex> lock(sdk);
    return profile(dng_space_DisplayP3::Get());
}
std::vector<uint8_t> srgbProfile() {
    std::lock_guard<std::mutex> lock(sdk);
    return profile(dng_space_sRGB::Get());
}

Source decode(const std::string& path,const Progress& progress) {
    report(progress,0);
    std::lock_guard<std::mutex> lock(sdk);
    try {
        LimitedAllocator allocator;
        dng_host host(&allocator);
        dng_file_stream stream(path.c_str());
        require(stream.Length()>8 && stream.Length()<=256ull*1024*1024,"Invalid DNG file size");
        dng_info info;
        info.Parse(host,stream);
        info.PostParse(host);
        require(info.IsValidDNG() && info.fMainIndex>=0,"Invalid DNG");
        const auto& ifd=*info.fIFD.at(info.fMainIndex);
        const bool cfa=ifd.fPhotometricInterpretation==piCFA && ifd.fSamplesPerPixel==1;
        require(cfa || (ifd.fPhotometricInterpretation==piLinearRaw && ifd.fSamplesPerPixel==3),
                "Expected CFA or three-channel LinearRaw");
        // Allow masked sensor margins, but never allocate a full 48 MP sensor.
        uint32 w=ifd.fImageWidth,h=ifd.fImageLength;
        require(w>=4 && h>=4 && w<=8192 && h<=8192 && uint64_t(w)*h<=16000000,
                "Sensor dimensions exceed input limits");
        AutoPtr<dng_negative> n(host.Make_dng_negative());
        n->Parse(host,stream,info);
        n->PostParse(host,stream,info);
        const int orientation=static_cast<int>(n->BaseOrientation().GetTIFF());
        require(orientation>=1 && orientation<=8,"Invalid DNG orientation");
        report(progress,8);
        n->ReadStage1Image(host,stream,info);
        report(progress,40);
        n->BuildStage2Image(host);
        report(progress,52);
        n->BuildStage3Image(host,-1);
        report(progress,70);
        auto im=n->Stage3Image();
        require(im && im->Planes()==3,"DNG needs three color planes after demosaic");
        const auto b=n->DefaultCropArea();
        require(im->Bounds().Contains(b) && b.W()>=4 && b.H()>=4 && b.W()<=8192 &&
                b.H()<=8192 && uint64_t(b.W())*b.H()<=13000000,"Unsupported crop (maximum 13 MP)");
        AutoPtr<dng_color_spec> spec(n->MakeColorSpec(dng_camera_profile_id()));
        if(n->HasCameraNeutral()) spec->SetWhiteXY(spec->NeutralToXY(n->CameraNeutral()));
        else if(n->HasCameraWhiteXY()) spec->SetWhiteXY(n->CameraWhiteXY());
        else throw std::runtime_error("DNG has no as-shot white balance");
        const auto matrix=dng_space_LinearP3::Get().MatrixFromPCS()*spec->CameraToPCS();
        require(matrix.Rows()==3 && matrix.Cols()==3,"Unsupported camera profile");
        Source out{Image({int(b.W()),int(b.H())}),orientation,cfa,int(ifd.fCompression)};
        std::vector<float> row(3*b.W());
        for(int y=b.t;y<b.b;++y) {
            if((y-b.t)%128==0) report(progress,70+29*(y-b.t)/int(b.H()));
            dng_pixel_buffer buf(dng_rect(y,b.l,y+1,b.r),0,3,ttFloat,pcInterleaved,row.data());
            im->Get(buf);
            for(uint32 x=0;x<b.W();++x) {
                float rgb[3];
                for(int c=0;c<3;++c) {
                    double v=0;
                    for(int k=0;k<3;++k) v+=matrix[c][k]*row[3*x+k];
                    if(!(std::abs(v)<=65504.)) throw std::runtime_error("Invalid linear sample");
                    rgb[c]=float(v);
                }
                out.image.pixel(int(x),y-b.t)=pack({rgb[0],rgb[1],rgb[2]});
            }
        }
        report(progress,100);
        return out;
    } catch(const dng_exception& e) {
        if(e.ErrorCode()==dng_error_memory) throw std::bad_alloc();
        throw std::runtime_error("DNG decode error "+std::to_string(e.ErrorCode()));
    }
}
} // namespace tl
