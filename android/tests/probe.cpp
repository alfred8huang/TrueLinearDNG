#include "image.hpp"
#include <fstream>
#include <iostream>
using namespace tl;
int main(int argc,char** argv) {
    try {
        Source src;
        Image raw;
        int mp=0;
        require(argc>=3,"probe input.dng output.rgba16f [w h mp]");
        if(argc==6) {
            src.image=Image({std::stoi(argv[3]),std::stoi(argv[4])});
            std::ifstream f(argv[1],std::ios::binary);
            require(bool(f.read((char*)src.image.pixels.data(),src.image.size.n()*8)),"input size");
            mp=std::stoi(argv[5]);
            Plan plan(src.image.size,canvas(src.image.size,mp));
            raw=Image(plan.dst);
            parallel((raw.size.h+127)/128,6,[&](int j) {
                for(int x=0;x<raw.size.w;x+=533) {
                    Box b{x,j*128,std::min(raw.size.w,x+533),std::min(raw.size.h,(j+1)*128)};
                    plan.render(src.image.view(),b,&raw.pixel(x,b.y0),raw.size.w);
                }
            });
        } else {
            src=decode(argv[1]);
            raw=std::move(src.image);
        }
        float lo=INFINITY,hi=-INFINITY;
        for(auto p:raw.pixels) {
            RGB v=unpack(p);
            require(p.a==1 && p3::finite(v),"bad sample");
            lo=std::min({lo,v.r,v.g,v.b}); hi=std::max(hi,p3::peak(v));
        }
        std::cout<<raw.size.w<<"x"<<raw.size.h<<" CFA="<<src.mosaic<<" compression="<<src.compression
                 <<" O="<<src.orientation<<" min="<<lo<<" max="<<hi<<" ICC="<<displayProfile().size()<<"\n";
        std::ofstream out(argv[2],std::ios::binary);
        require(bool(out.write((char*)raw.pixels.data(),raw.size.n()*8)),"write");
    } catch(const std::exception& e) {std::cerr<<e.what()<<"\n";return 1;}
}
