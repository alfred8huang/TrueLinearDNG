// SPDX-License-Identifier: MIT
#include "export.hpp"
#include <cerrno>
#include <csetjmp>
#include <fcntl.h>
#include <unistd.h>
#include <zlib.h>
extern "C" {
#include "jpeglib.h"
}

namespace tl {
Output::Output(const std::string& destination):path(destination) {
    int fd=::open(path.c_str(),O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC,0600);
    if(fd<0) throw std::runtime_error(errno==EEXIST?"Output already exists":"Cannot create output");
    file=fdopen(fd,"wb");
    if(!file) {close(fd);unlink(path.c_str());throw std::runtime_error("Cannot open output");}
}
Output::~Output() {
    if(file) fclose(file);
    if(!path.empty()) unlink(path.c_str());
}
void Output::write(const void* data,size_t n) {
    if(n && fwrite(data,1,n,file)!=n) throw std::runtime_error("Output write failed");
}
long Output::tell() const {
    long pos=ftell(file);
    require(pos>=0,"Cannot measure output");
    return pos;
}
void Output::seek(long offset) {require(!fseek(file,offset,SEEK_SET),"Cannot seek output");}
void Output::commit() {
    int status=fclose(file);
    file=nullptr;
    require(status==0,"Cannot finish writing output");
    path.clear();
}

namespace {
class PNG {
    Output& out;
    z_stream stream{};
    std::array<uint8_t,65536> buffer{};
    void be32(uint32_t value) {
        uint8_t b[]={uint8_t(value>>24),uint8_t(value>>16),uint8_t(value>>8),uint8_t(value)};
        out.write(b,4);
    }
    void chunk(const char* name,const void* bytes,unsigned size) {
        be32(size);out.write(name,4);out.write(bytes,size);
        uLong c=crc32(0,reinterpret_cast<const Bytef*>(name),4);
        if(size) c=crc32(c,static_cast<const Bytef*>(bytes),size);
        be32(uint32_t(c));
    }
public:
    explicit PNG(Output& output,Size size):out(output) {
        const unsigned char magic[]={137,80,78,71,13,10,26,10};
        out.write(magic,8);
        const uint8_t ihdr[]={0,0,uint8_t(size.w>>8),uint8_t(size.w),0,0,uint8_t(size.h>>8),
                              uint8_t(size.h),16,2,0,0,0};
        chunk("IHDR",ihdr,sizeof(ihdr));
        const auto icc=displayProfile();
        uLongf len=compressBound(icc.size());
        const char profile[]="Display P3";
        std::vector<uint8_t> payload(sizeof(profile)+1+len,0);
        std::memcpy(payload.data(),profile,sizeof(profile));
        require(compress(payload.data()+sizeof(profile)+1,&len,icc.data(),icc.size())==Z_OK,"Cannot encode ICC");
        chunk("iCCP",payload.data(),unsigned(sizeof(profile)+1+len));
        require(deflateInit(&stream,3)==Z_OK,"Cannot initialize PNG");
    }
    ~PNG(){deflateEnd(&stream);}
    void feed(uint8_t* data,unsigned n,bool final=false) {
        stream.next_in=data;stream.avail_in=n;
        do {
            stream.next_out=buffer.data();stream.avail_out=unsigned(buffer.size());
            int rc=deflate(&stream,final?Z_FINISH:Z_NO_FLUSH);
            require(rc==Z_OK || rc==Z_STREAM_END,"PNG compression failed");
            unsigned count=unsigned(buffer.size())-stream.avail_out;
            if(count) chunk("IDAT",buffer.data(),count);
            if(rc==Z_STREAM_END) break;
        } while(stream.avail_in || final);
        if(final) chunk("IEND",nullptr,0);
    }
};

void writePng(Output& out,const Pipeline& pipe,const Progress& progress) {
    auto s=pipe.displaySize();
    PNG png(out,s);
    std::vector<uint8_t> row(1+6*s.w);
    row[0]=1; // Sub, in big-endian byte order.
    pipe.bands(Stage::Graded,true,[&](int,const Half4* src,int count) {
        for(int y=0;y<count;++y) {
            auto* p=row.data()+1;
            for(int x=0;x<s.w;++x) {
                RGB rgb=unpack(*src++);
                for(float c:{rgb.r,rgb.g,rgb.b}) {
                    uint16_t value=uint16_t(encode(c)*65535.f+.5f);
                    *p++=uint8_t(value>>8); *p++=uint8_t(value);
                }
            }
            for(int i=int(row.size())-1;i>=7;--i) row[i]=uint8_t(row[i]-row[i-6]);
            png.feed(row.data(),unsigned(row.size()));
        }
    },progress);
    png.feed(nullptr,0,true);
}

// Each setjmp target only spans IJG calls with trivial temporaries. C++
// objects owned by the caller are always destroyed normally on failure.
struct Jpeg {
    jpeg_compress_struct c{};
    jpeg_error_mgr errors{};
    std::jmp_buf jump;
    ~Jpeg(){if(c.mem) jpeg_destroy_compress(&c);}
    void init(Output& out,Size size,const std::vector<uint8_t>& profile) {
        c.err=jpeg_std_error(&errors);
        c.client_data=this;
        errors.error_exit=[](j_common_ptr ctx) {std::longjmp(static_cast<Jpeg*>(ctx->client_data)->jump,1);};
        if(setjmp(jump)) throw std::runtime_error("Cannot initialize JPEG");
        jpeg_create_compress(&c);
        jpeg_stdio_dest(&c,out.handle());
        c.image_width=size.w;c.image_height=size.h;
        c.input_components=3;c.in_color_space=JCS_RGB;
        jpeg_set_defaults(&c);
        for(int i=0;i<3;++i) c.comp_info[i].h_samp_factor=c.comp_info[i].v_samp_factor=1;
        jpeg_set_quality(&c,95,TRUE);
        jpeg_start_compress(&c,TRUE);
        jpeg_write_marker(&c,JPEG_APP0+2,profile.data(),unsigned(profile.size()));
    }
    void write(JSAMPROW row) {
        if(setjmp(jump)) throw std::runtime_error("JPEG write failed");
        if(row) {if(jpeg_write_scanlines(&c,&row,1)!=1) throw std::runtime_error("JPEG row failed");}
        else jpeg_finish_compress(&c);
    }
};
void writeJpeg(Output& out,const Pipeline& pipe,const Progress& progress) {
    Size s=pipe.displaySize();
    Jpeg jpg;
    auto profile=srgbProfile();
    const uint8_t marker[]={'I','C','C','_','P','R','O','F','I','L','E',0,1,1};
    profile.insert(profile.begin(),std::begin(marker),std::end(marker));
    require(profile.size()<=65533,"JPEG profile too large");
    jpg.init(out,s,profile);
    std::vector<JSAMPLE> row(3*s.w);
    pipe.bands(Stage::Graded,true,[&](int,const Half4* src,int count) {
        for(int y=0;y<count;++y) {
            auto* p=row.data();
            for(int x=0;x<s.w;++x) {
                auto rgb=srgb(unpack(*src++));
                for(float v:{rgb.r,rgb.g,rgb.b}) *p++=uint8_t(v*255.f+.5f);
            }
            jpg.write(row.data());
        }
    },progress);
    jpg.write(nullptr);
}
}
void exportFile(const Source& src,const Look& lut,const Settings& settings,
                const std::string& path,Format format,const Progress& progress) {
    Output output(path);
    Pipeline pipe(src,lut,settings,progress);
    switch(format) {
        case Format::Heic10:writeHeic(output,pipe,settings.workers,progress);break;
        case Format::Png16:writePng(output,pipe,progress);break;
        case Format::Jpeg:writeJpeg(output,pipe,progress);break;
        default:throw std::invalid_argument("Unknown format");
    }
    report(progress,100);
    output.commit();
}
} // namespace tl
