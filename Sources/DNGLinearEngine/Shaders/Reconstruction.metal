// Reconstruct in linear light before the optional optical pass.
#include <metal_stdlib>
using namespace metal;
#pragma clang fp contract(off)

struct Basis { float left,right,start,end,area; };
struct Span { int first,n; float f[2],mixed; Basis basis[2]; };
struct Point { float3 v; float z; };
struct Size { int w,h; };
// Canonical 12-sample EASU cross, omitting the four corners of a 4x4 neighbourhood.
//             0  1
//          2  3  4  5
//          6  7  8  9
//            10 11
constant int dx[]={0,1,-1,0,1,2,-1,0,1,2,0,1};
constant int dy[]={-1,-1,0,0,0,0,1,1,1,1,2,2};
constant int center[]={3,4,7,8},up[]={0,1,3,4},down[]={7,8,10,11};
struct Ellipse {float xx,xy,yy,sharp;};
inline float exchange(float a,float b,bool mild){
    const float delta=a-b, d2=delta*delta;
    // A symmetric edge conductance makes the transfer area-preserving, even at image edges.
    return .00625f/(1.f+20.f*d2)+(mild?.012f*d2/(.04f+d2):0.f);
}
struct Couplings {float g[4][4];};
inline Ellipse prepare(thread const Point taps[12],int ix,int iy,Size size,bool mild,thread Couplings& links){
    float xx=0,xy=0,yy=0,curve=0,range=.0001f;
    for(int i=0;i<4;i++){
        const int k=center[i];
        float gx=(taps[k+1].z-taps[k-1].z)*.5f,gy=(taps[down[i]].z-taps[up[i]].z)*.5f;
        xx+=gx*gx;xy+=gx*gy;yy+=gy*gy;
        const int px=ix+dx[k],py=iy+dy[k];
        if(px<0 || py<0 || px>=size.w || py>=size.h)continue;
        const int other[]={k-1,k+1,up[i],down[i]};
        curve+=abs(taps[k-1].z+taps[k+1].z-2.f*taps[k].z)
              +abs(taps[up[i]].z+taps[down[i]].z-2.f*taps[k].z);
        for(int d=0;d<4;d++){
            const int j=other[d];
            range+=abs(taps[k].z-taps[j].z);
            const int x=ix+dx[j],y=iy+dy[j];
            if(x<0 || y<0 || x>=size.w || y>=size.h)continue;
            links.g[i][d]=exchange(taps[k].z,taps[j].z,mild);
        }
    }
    const float inv=1.f/(xx+yy+.0025f);
    const float coh=sqrt((xx-yy)*(xx-yy)+4.f*xy*xy)*inv;
    const float uni=.96f-.23f*coh;
    const float strength=(mild?1.65f:2.5f)*inv;
    const float sharp=.32f*clamp((curve/range-.15f)/.6f,0.f,1.f);
    return {uni+strength*xx,2.f*strength*xy,uni+strength*yy,sharp};
}
inline float ellipseWeight(Ellipse g,float x,float y){
    // Positive rational ellipse. No negative Lanczos lobes, no display-space clipping.
    const float d=g.xx*x*x+g.xy*x*y+g.yy*y*y;
    float w=1.f/(1.f+d); w*=w;return w*w;
}

// Integrate the linear tent over one output footprint, without exceeding the
// 12-tap cross. Reassign the tensor-product mixed term as a central 2x2 stencil.
// It preserves both first moments, and restores the total mass of every source tap.
template<int N> inline void prior(device const Span& xs,device const Span& ys,thread const Couplings& links,
                                    thread float (&base)[N][12],thread float (&mass)[12]){
    float mix=xs.mixed*ys.mixed,capacity=0.f,room[N]={};
    for(int j=0;j<N;j++){
        auto& b=base[j];
        const Basis& x=xs.basis[j%xs.n];
        const Basis& y=ys.basis[j/xs.n];
        const float lx[]={x.left,x.right},ly[]={y.left,y.right};
        const float tx[]={x.end-2*x.start,x.start-2*x.end};
        const float ty[]={y.end-2*y.start,y.start-2*y.end};
        b[0]=lx[0]*y.start;b[1]=lx[1]*y.start;
        b[2]=x.start*ly[0];b[5]=x.end*ly[0];b[6]=x.start*ly[1];b[9]=x.end*ly[1];
        b[10]=lx[0]*y.end;b[11]=lx[1]*y.end;
        for(int i=0;i<4;i++){
            const int k=center[i],u=dx[k],v=dy[k];
            b[k]=lx[u]*ly[v]+tx[u]*ly[v]+lx[u]*ty[v];
        }
        for(int i=0;i<4;i++){
            const int k=center[i],p[]={k-1,k+1,up[i],down[i]};
            const float area=(dx[k]?x.area:1.f-x.area)*(dy[k]?y.area:1.f-y.area);
            for(int d=0;d<4;d++){
                float transfer=area*links.g[i][d];
                b[p[d]]+=transfer;b[k]-=transfer;
            }
        }
        room[j]=mix>0?min(b[4],b[7]):min(b[3],b[8]);
        capacity+=room[j];
    }

    for(int j=0;j<N;j++){
        auto& b=base[j];
        float delta=capacity>0 ? mix*room[j]/capacity : 0.f;
        b[3]+=delta;b[4]-=delta;b[7]-=delta;b[8]+=delta;
        for(int k=0;k<12;k++)mass[k]+=b[k];
    }
}

template<int N> inline void weights(device const Span& xs,device const Span& ys,Ellipse g,
        thread const Couplings& links,thread float (&a)[N][12]){
    float base[N][12],mass[12]={};
    prior(xs,ys,links,base,mass);
    float sum[N]={};
    for(int k=0;k<12;k++){
        float denom=0.f;
        for(int j=0;j<N;j++){
            float q=N==1?1.f:ellipseWeight(g,float(dx[k])-xs.f[j%xs.n],float(dy[k])-ys.f[j/xs.n]);
            a[j][k]=q;denom+=q;
        }
        float factor=mass[k]/denom;
        for(int j=0;j<N;j++){
            a[j][k]*=factor;sum[j]+=a[j][k];
        }
    }
    // Reallocate row surplus inside this cell. Column masses are unchanged by the redistribution.
    float deficit=0.f,carry[12]={};
    for(int j=0;j<N;j++){
        if(sum[j]<=1.f){deficit+=1.f-sum[j];continue;}
        float factor=1.f/sum[j];
        for(int k=0;k<12;k++){
            float v=a[j][k]*factor;
            carry[k]+=a[j][k]-v;
            a[j][k]=v;
        }
    }
    float blend=.90f;
    for(int j=0;j<N;j++){
        const float part=(sum[j]<1.f && deficit>0)?(1.f-sum[j])/deficit:0.f;
        float ex=0,ey=0;
        for(int k=0;k<12;k++){
            a[j][k]+=part*carry[k];
            ex+=(base[j][k]-a[j][k])*dx[k];
            ey+=(base[j][k]-a[j][k])*dy[k];
        }
        // Restore the footprint centroid on ramps. Keep limited directional sharpening
        // only when the signed guide shows curvature. All rows share one positivity limiter.
        const float m=.5f*(1.f-g.sharp);
        a[j][3]-=m*(ex+ey);a[j][4]+=m*(ex-ey);
        a[j][7]+=m*(ey-ex);a[j][8]+=m*(ex+ey);
        for(int i=0;i<4;i++){ int k=center[i]; if(a[j][k]<0.f)
            blend=min(blend,base[j][k]/(base[j][k]-a[j][k]));}
    }
    for(int j=0;j<N;j++){
        float norm=0.f;
        for(int k=0;k<12;k++){
            a[j][k]=max(0.f,base[j][k]+blend*(a[j][k]-base[j][k]));
            norm+=a[j][k];
        }
        float inv=1.f/norm;
        for(int k=0;k<12;k++)a[j][k]*=inv;
    }
}

// One invocation owns every output center in its source cell.
struct Region {
    int2 size, origin, cell, output, extent;
    int mild, audit;
};
template<int N>
void emit(thread const Point* taps, device const Span& xs, device const Span& ys,
          Ellipse g, thread const Couplings& links, constant Region& r,
          texture2d<half,access::write> dst, texture2d<half,access::write> hot) {
    float a[N][12];
    weights<N>(xs,ys,g,links,a);
    for(int j=0;j<N;j++){
        int2 p=int2(xs.first+j%xs.n,ys.first+j/xs.n)-r.output;
        if(any(p<0)||any(p>=r.extent))continue;
        float3 rgb=0,h=0;
        for(int k=0;k<12;k++){
            float3 v=taps[k].v;
            rgb+=v*a[j][k];
            if(r.audit && any(v>1.f))h+=v*a[j][k];
        }
        dst.write(half4(half3(rgb),1),uint2(p));
        if(r.audit)hot.write(half4(half3(h),1),uint2(p));
    }
}

kernel void reconstruct(texture2d<half,access::read> src [[texture(0)]],
                        texture2d<half,access::write> dst [[texture(1)]],
                        texture2d<half,access::write> hot [[texture(2)]],
                        constant Region& r [[buffer(0)]],
                        device const Span* xs [[buffer(1)]],
                        device const Span* ys [[buffer(2)]],
                        uint2 tid [[thread_position_in_grid]]) {
    int2 c=r.cell+int2(tid);
    Point taps[12];
    for(int k=0;k<12;k++){
        int2 p=clamp(c+int2(dx[k],dy[k]),int2(0),r.size-1)-r.origin;
        float3 v=float3(src.read(uint2(p)).rgb);
        float y=.22897456f*v.r+.69173852f*v.g+.07928691f*v.b;
        taps[k]={v,asinh(y/.06f)};
    }
    Couplings links={};
    Ellipse g=prepare(taps,c.x,c.y,Size{r.size.x,r.size.y},r.mild,links);
    device const Span& x=xs[c.x+1];
    device const Span& y=ys[c.y+1];
    switch(x.n*y.n){
        case 1: emit<1>(taps,x,y,g,links,r,dst,hot);break;
        case 2: emit<2>(taps,x,y,g,links,r,dst,hot);break;
        case 4: emit<4>(taps,x,y,g,links,r,dst,hot);break;
    }
}

inline void swap(thread int& a,thread int& b){int t=a;a=b;b=t;}
inline int index65(int3 p){return p.x+65*(p.y+65*p.z);}
inline float3 lookupVertex(device const packed_float3* lut,int3 p){
    int3 base=max(p,0);
    float3 first=lut[index65(base)],v=first;
    for(int i=0;i<3;i++)if(p[i]<0){
        int3 next=base;
        next[i]++;
        v+=(float3(lut[index65(next)])-first)*float(p[i]);
    }
    return v;
}
kernel void finish(texture2d<half,access::read> src [[texture(0)]],
                   texture2d<half,access::write> dst [[texture(1)]],
                   device const packed_float3* lut [[buffer(0)]],
                   uint2 p [[thread_position_in_grid]]){
    float3 v=float3(src.read(p).rgb);
    float m=max(v.x,max(v.y,v.z));
    if(m>.75f){
        float t=(m-.75f)*4.f;
        v*=(1.f-.25f*(1.f+2.f*t)/(1.f+3.f*t*(1.f+t)))/m;
    }
    float3 f=v*64.f;
    int3 lo=min(int3(floor(f)),63);
    f-=float3(lo);
    int i=0,j=1,k=2;
    if(f[i]<f[j])swap(i,j);
    if(f[j]<f[k])swap(j,k);
    if(f[i]<f[j])swap(i,j);
    float3 a=lookupVertex(lut,lo);
    lo[i]++;
    float3 b=lookupVertex(lut,lo);
    lo[j]++;
    float3 c=lookupVertex(lut,lo);
    lo[k]++;
    float3 d=lookupVertex(lut,lo);
    float3 out=a+(b-a)*f[i]+(c-b)*f[j]+(d-c)*f[k];
    dst.write(half4(half3(out),1),p);
}


// Four source pixels per axis per thread. Extract highlight energy BEFORE
// pooling, so isolated and saturated colored lights survive the reduction.
kernel void seedOptics(texture2d<half,access::read> src [[texture(0)]],
                       texture2d<half,access::write> fine [[texture(1)]],
                       texture2d<half,access::write> glow [[texture(2)]],
                       constant uint4& rect [[buffer(0)]],
                       uint2 p [[thread_position_in_grid]]) {
    uint2 cell=rect.xy/4+p;
    float4 energy=0;
    for(uint y=0;y<2;y++) for(uint x=0;x<2;x++){
        uint2 offset=uint2(x,y);
        float3 sum=0;
        for(uint j=0;j<2;j++) for(uint i=0;i<2;i++){
            uint2 q=min(p*4+offset*2+uint2(i,j),rect.zw-1);
            float3 v=float3(src.read(q).rgb);
            sum+=v;
            float m=max(v.x,max(v.y,v.z));
            if(m>1.f)energy+=float4(v*((m-1.f)/m),m-1.f);
        }
        uint2 out=cell*2+offset;
        if(out.x<fine.get_width() && out.y<fine.get_height())
            fine.write(half4(half3(sum*.25f),1),out);
    }
    glow.write(half4(energy*.0625f),cell);
}

inline float4 edge(texture2d<half,access::read> src,int2 p,int2 extent){
    return float4(src.read(uint2(clamp(p,int2(0),extent-1))));
}

// Symmetric eight-tap binomial low-pass centered between fine texels.
constant float diffusionKernel[8]={1,7,21,35,35,21,7,1};
kernel void diffuse(texture2d<half,access::read> src [[texture(0)]],
                    texture2d<half,access::write> dst [[texture(1)]],
                    uint2 p [[thread_position_in_grid]]){
    int2 n=int2(src.get_width(),src.get_height());
    float3 sum=0;
    for(int y=0;y<8;y++)for(int x=0;x<8;x++)
        sum+=edge(src,int2(p)*2+int2(x,y)-3,n).rgb*(diffusionKernel[x]*diffusionKernel[y]);
    dst.write(half4(half3(sum/16384.f),1),p);
}

kernel void reduceHalo(texture2d<half,access::read> src [[texture(0)]],
                       texture2d<half,access::write> dst [[texture(1)]],
                       uint2 p [[thread_position_in_grid]]){
    int2 n=int2(src.get_width(),src.get_height());
    float sum=0;
    for(int y=0;y<2;y++)for(int x=0;x<2;x++)
        sum+=edge(src,int2(p)*2+int2(x,y),n).a;
    dst.write(half4(half(sum*.25f),0,0,1),p);
}

// Separable 17-tap Gaussian. The half-scale image is reused as scratch,
// so the active rectangle, not the texture extent, defines the boundary.
kernel void scatter(texture2d<half,access::read> src [[texture(0)]],
                    texture2d<half,access::write> dst [[texture(1)]],
                    constant int4& args [[buffer(0)]],
                    constant float* weights [[buffer(1)]],
                    uint2 p [[thread_position_in_grid]]){
    float4 sum=0;
    for(int k=-8;k<=8;k++)sum+=edge(src,int2(p)+k*args.zw,args.xy)*weights[abs(k)];
    dst.write(half4(sum),p);
}

inline float3 bilinear(texture2d<half,access::read> src,float2 uv){
    int2 n=int2(src.get_width(),src.get_height());
    int2 i=int2(floor(uv));
    float2 f=uv-float2(i);
    float3 a=edge(src,i,n).rgb, b=edge(src,i+int2(1,0),n).rgb;
    float3 c=edge(src,i+int2(0,1),n).rgb, d=edge(src,i+1,n).rgb;
    return mix(mix(a,b,f.x),mix(c,d,f.x),f.y);
}

// One thread owns one tile texel. All coordinates use the global pixel center.
// No optical sample reads another output texel. The 24px source halo is unchanged.
kernel void composeOptics(texture2d<half,access::read_write> scene [[texture(0)]],
                          texture2d<half,access::read> soft [[texture(1)]],
                          texture2d<half,access::read> glow [[texture(2)]],
                          texture2d<half,access::read> halo [[texture(3)]],
                          constant uint2& origin [[buffer(0)]],
                          constant float2& scale [[buffer(1)]],
                          constant float4& amount [[buffer(2)]],
                          uint2 p [[thread_position_in_grid]]){
    float2 center=(float2(p+origin)+.5f)*scale;
    float3 v=float3(scene.read(p).rgb);
    float3 diff=bilinear(soft,center*.25f-.5f);
    float3 bloom=bilinear(glow,center*.25f-.5f);
    float red=bilinear(halo,center*.125f-.5f).r;
    float3 out=v+amount.x*(diff-v)+amount.y*bloom+
               amount.z*red*float3(1.f,.22f,.055f);
    scene.write(half4(half3(out),1),p);
}

// Only files with a custom domain enter this kernel. Unit-domain tables
// retain the original signed extension and FP32 finish kernel byte for byte.
kernel void finishDomain(texture2d<half,access::read> src [[texture(0)]],
                         texture2d<half,access::write> dst [[texture(1)]],
                         device const packed_float3* lut [[buffer(0)]],
                         constant float4* domain [[buffer(1)]],
                         uint2 p [[thread_position_in_grid]]){
    float3 v=float3(src.read(p).rgb);
    float m=max(v.x,max(v.y,v.z));
    if(m>.75f){
        float t=(m-.75f)*4.f;
        v*=(1.f-.25f*(1.f+2.f*t)/(1.f+3.f*t*(1.f+t)))/m;
    }
    float3 u=(v-domain[0].xyz)/domain[1].xyz;
    // Preserve the signed extension for negative coordinates on zero-based axes.
    u=select(clamp(u,0.f,1.f),clamp(u,-65504.f,1.f),domain[0].xyz==0.f);
    float3 f=u*64.f;
    int3 lo=min(int3(floor(f)),63);
    f-=float3(lo);
    int i=0,j=1,k=2;
    if(f[i]<f[j])swap(i,j);
    if(f[j]<f[k])swap(j,k);
    if(f[i]<f[j])swap(i,j);
    float3 a=lookupVertex(lut,lo);
    lo[i]++;
    float3 b=lookupVertex(lut,lo);
    lo[j]++;
    float3 c=lookupVertex(lut,lo);
    lo[k]++;
    float3 d=lookupVertex(lut,lo);
    float3 out=a+(b-a)*f[i]+(c-b)*f[j]+(d-c)*f[k];
    dst.write(half4(half3(out),1),p);
}
