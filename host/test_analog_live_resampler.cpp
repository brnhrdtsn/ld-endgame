#include "../hps/analog_live_resampler.hpp"
#include <cassert>
#include <ctime>
#include <fstream>
#include <iostream>
#include <vector>

using audio_tbc::PCM;
using analog_live::Quality;

int main(int argc,char** argv) {
    if (argc != 2) return 2;
    std::ifstream file(argv[1]);
    audio_tbc::Coefficients table{};
    for (auto& phase:table) for (auto& order:phase) for (auto& c:order)
        if (!(file>>c)) return 3;
    analog_live::Resampler best(table,Quality::best),medium(table,Quality::medium),cubic(table,Quality::cubic);
    std::array<PCM,128> hist{};
    analog_live::ValidHistory validity;
    uint32_t random=31;
    auto draw=[&](){random=random*1664525+1013904223;return int16_t(random>>16);};
    unsigned phase=0,outputs=0;
    uint64_t center=31;
    for (uint64_t i=0;i<100000;++i) {
        uint8_t good=3;
        if (i%511==0) good=uint8_t((i/511)%4);
        hist[i%64]=hist[i%64+64]={draw(),draw(),good};
        validity.push(good);
        if (i<center+32) continue;
        auto* window=hist.data()+(center-31)%64;
        PCM ref=audio_tbc::resample(table,window,64,0,{31,(phase<<20)/147,true,false});
        PCM got=best.sample(phase,window,validity.mask());
        assert(ref.left==got.left && ref.right==got.right && ref.good==got.good);
        for (auto* alt:{&medium,&cubic}) {
            auto pcm=alt->sample(phase,window,validity.mask());
            assert(pcm.good==ref.good && ((pcm.good&1)||!pcm.left) && ((pcm.good&2)||!pcm.right));
        }
        ++outputs;
        phase+=160; center+=phase/147; phase%=147;
    }
    std::cout<<"exact "<<outputs<<"\n";
    std::vector<PCM> input(48000+64);
    for (auto& frame:input) frame={draw(),draw(),3};
    // Same 30 s workload, including per-frame validity accounting on new paths.
    for(unsigned run=0;run<4;++run) for(unsigned k=0;k<4;++k){
        unsigned mode=(run+k)%4, rem=0, index=0;
        uint64_t checksum=0;
        analog_live::ValidHistory good;
        for (unsigned i=0;i<64;++i) good.push(3);
        auto start=std::clock();
        for(unsigned i=0;i<30*44100;++i){
            auto* w=input.data()+index;
            PCM pcm;
            if (mode==0) pcm=audio_tbc::resample(table,w,64,0,{31,(rem<<20)/147,true,false});
            else pcm=(mode==1?best:mode==2?medium:cubic).sample(rem,w,good.mask());
            checksum=checksum*33+uint16_t(pcm.left)+uint16_t(pcm.right);
            rem+=160;
            for(unsigned j=0;j<rem/147;++j){
                if(mode) good.push(input[index+64].good);
                if (++index==48000)index=0;
            }
            rem%=147;
        }
        std::cout<<"cpu "<<mode<<" "<<double(std::clock()-start)/CLOCKS_PER_SEC<<" "<<checksum<<"\n";
    }
    for (int freq:{1000,10000,15000,18000,20000,23000}) {
        const double w=2*std::numbers::pi*freq/48000;
        for(size_t i=0;i<input.size();++i) input[i]={int16_t(std::lround(24000*std::cos(w*i))),
                                                     int16_t(std::lround(24000*std::sin(w*i))),3};
        for(auto* filter:{&best,&medium,&cubic}){
            double real=0,imag=0,power=0;
            for(unsigned i=0;i<44100;++i){
                unsigned offset=i*160/147, phase=i*160%147;
                auto p=filter->sample(phase,input.data()+offset,3);
                double z=w*(31.+i*160./147), l=p.left/24000.,r=p.right/24000.;
                real+=std::cos(z)*l+std::sin(z)*r; imag+=std::cos(z)*r-std::sin(z)*l;
                power+=l*l+r*r;
            }
            double fundamental=(real*real+imag*imag)/(44100.*44100);
            std::cout<<"tone "<<freq<<" "<<(filter==&best?"best":filter==&medium?"medium":"cubic")
                     <<" "<<10*std::log10(fundamental)<<" "<<10*std::log10(power/44100)<<"\n";
        }
    }
}
