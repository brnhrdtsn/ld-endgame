#include "efm_playback_budget.hpp"
#include <cassert>
#include <iostream>
int main(){auto b=EfmPlaybackBudget::parse("66538438656");assert(b.samples==66538438656ULL&&b.seconds==1784&&b.blocks==6819840);assert(EfmPlaybackBudget::parse(nullptr).seconds==720);assert(EfmPlaybackBudget::parse("288000000000").seconds==7320);
 for(auto s:{"","0","-16","17","288000000016","18446744073709551616","16x"}){bool failed=false;try{EfmPlaybackBudget::parse(s);}catch(...){failed=true;}assert(failed);}
 std::cout<<"PASS exact playback extent/watchdog/block budget\n";}
