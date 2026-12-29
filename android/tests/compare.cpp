// Optional offline comparison against external sensor-order FP16 reference tiles.
// Reference stream: little-endian x,y,w,h, then two RGBA16F planes, per tile.
#include "pipeline.hpp"
#include <fstream>
#include <iostream>
#include <iomanip>
using namespace tl;
struct Accuracy {
    size_t samples=0, mismatch=0;
    double l1=0,max=0;
    void count(RGB a, RGB b) {
        auto d=a-b;
        require(p3::finite(d),"nonfinite result");
        samples+=3;
        mismatch+=(d.r!=0)+(d.g!=0)+(d.b!=0);
        l1+=std::abs(d.r)+std::abs(d.g)+std::abs(d.b);
        max=std::max(max,double(p3::absmax(d)));
    }
    void print(const char* title) {
        std::cout<<title<<" n="<<samples<<" differing="<<mismatch<<" MAE="<<l1/samples<<" max="<<max<<"\n";
    }
};
int main(int argc,char** argv) {
    try {
        require(argc==7,"compare source.rgba16f width height size look.cube expected.tiles");
        Source src;
        src.image=Image({std::stoi(argv[2]),std::stoi(argv[3])});
        std::ifstream in(argv[1],std::ios::binary),ref(argv[6],std::ios::binary);
        require(bool(in.read(reinterpret_cast<char*>(src.image.pixels.data()),src.image.size.n()*8)),"input");
        Settings settings;
        settings.mp=std::stoi(argv[4]);
        Look look(argv[5],false);
        Pipeline pipe(src,look,settings);
        Accuracy scene,grade;
        size_t seen=0;
        while(seen<pipe.sensorSize().n()) {
            int32_t rect[4];
            require(bool(ref.read((char*)rect,16)),"rect");
            Box b{rect[0],rect[1],rect[0]+rect[2],rect[1]+rect[3]};
            require(b.w()>0 && b.w()<=4096 && b.h()>0 && b.h()<=4096,"bad reference");
            Image data({b.w(),b.h()}),expected(data.size);
            pipe.tile(b,data.pixels.data(),b.w(),Stage::Scene,false);
            seen+=data.size.n();
            for(auto* metric:{&scene,&grade}) {
                require(bool(ref.read((char*)expected.pixels.data(),data.size.n()*8)),"read");
                for(size_t i=0;i<data.size.n();++i) {
                    auto v=data.pixels[i];
                    if(metric==&grade) v=pack(look.apply(unpack(v)));
                    require(v.a==1 && expected.pixels[i].a==1,"alpha");
                    metric->count(unpack(v),unpack(expected.pixels[i]));
                }
            }
        }
        scene.print("scene");grade.print("grade");
        require(seen==pipe.sensorSize().n(),"coverage");
    } catch (const std::exception& e) {std::cerr<<e.what()<<'\n';return 1;}
}
