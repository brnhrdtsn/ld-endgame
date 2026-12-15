// SPDX-License-Identifier: GPL-3.0-or-later
#include "dec_f2sectioncorrection.h"
#include "dec_tvaluestochannel.h"
#include "endgame_bounds.h"
#include "dec_f2sectiontof1section.h"
#include <cstdio>
#include "subcode.h"
#include "efm_subcode_clock.hpp"
#include <stdexcept>
static F2Section section(int time,bool valid=true) {
 F2Section s;s.metadata.setValid(valid);s.metadata.setAbsoluteSectionTime(SectionTime(time));return s;
}
static void acquire(F2SectionCorrection &c) {
 for(int i=0;i<8;i++){c.pushSection(section(i));while(c.isReady())c.popSection();}
}
static void subcode_tests() {
 // Independent Q bit packing and bitwise CRC, no Subcode::toData roundtrip.
 for (const char *digits : {"0000000000000", "1234567890123", "9999999999999"}) {
  for(int bad=-1;bad<13;++bad) {
   QByteArray q(12,0);q[0]=2;q[9]=0x23;quint64 expected=0;
   for(int i=0;i<13;++i){unsigned d=digits[i]-'0';expected=expected*10+d;if(i==bad)d=10;q[1+i/2]=char(quint8(q[1+i/2])|(d<<((i%2)?0:4)));}
   unsigned crc=0;for(int i=0;i<10;++i){crc^=quint8(q[i])<<8;for(int j=0;j<8;++j)crc=((crc<<1)^((crc&0x8000)?0x1021:0))&65535;}crc^=65535;
   q[10]=char(crc>>8);q[11]=char(crc);
   QByteArray data(98,0);for(int i=0;i<96;++i)if(quint8(q[i/8])&(128>>(i%8)))data[i+2]=0x40;
   Subcode decoder;auto m=decoder.fromData(data);
   if(bad>=0){if(m.isValid())throw std::runtime_error("invalid BCD accepted");}
   else if(!m.isValid()||m.qMode()!=SectionMetadata::QMode2||m.upcEanCode()!=expected||m.absoluteSectionTime().frames()!=23)throw std::runtime_error("Q2 digit decode");
  }
 }
 puts("PASS 42 Q2 cases: 13-digit range, leading zeros, every invalid digit position");
}
static SectionMetadata parse_q(QByteArray q, bool corrupt=false) {
 unsigned crc=0;for(int i=0;i<10;++i){crc^=quint8(q[i])<<8;for(int j=0;j<8;++j)crc=((crc<<1)^((crc&0x8000)?0x1021:0))&65535;}crc^=65535;
 q[10]=char(crc>>8);q[11]=char(crc);if(corrupt)q[4]=char(quint8(q[4])^1);
 QByteArray data(98,0);for(int i=0;i<96;++i)if(quint8(q[i/8])&(128>>(i%8)))data[i+2]=0x40;
 Subcode d;return d.fromData(data);
}
static void leadin_tests() {
 const auto base=QByteArray::fromHex("010001164104000002000000");
 auto first=parse_q(base);
 if(!first.isValid()||first.isRepaired()||!first.endgame_leadin_clock||first.absoluteSectionTime().frames()!=75079)throw std::runtime_error("lead-in clock");
 for(int point:{1,0xa0,0xa1,0xa2}) {
  auto q=base;q[2]=char(point);q[7]=char(0x90);auto m=parse_q(q);
  if(!m.isValid()||m.isRepaired()||m.absoluteSectionTime()!=first.absoluteSectionTime())throw std::runtime_error("TOC interpreted as timestamp");
 }
 if(parse_q(base,true).isValid())throw std::runtime_error("repaired CRC accepted for lead-in");
 for(auto item:{std::pair<int,int>{3,0x1a},{3,0x60},{4,0x60},{4,0xfa},{5,0x75},{5,0x8a}}){auto q=base;q[item.first]=char(item.second);if(parse_q(q).isValid())throw std::runtime_error("bad MSF accepted");}
 auto q=base;q[5]=5;auto next=parse_q(q);endgame_qualify_subcode_clock(next,first);if(!next.isValid())throw std::runtime_error("clock advance");
 q=QByteArray::fromHex("020000000000000000230000");auto catalog=parse_q(q);endgame_qualify_subcode_clock(catalog,first);if(catalog.isValid())throw std::runtime_error("partial Q2 clock accepted");
 q[0]=3;auto mode3=parse_q(q);if(mode3.isValid())throw std::runtime_error("unsupported Q3 accepted");
 auto normal=parse_q(QByteArray::fromHex("040501005765001449520000"));if(!normal.isValid()||normal.endgame_leadin_clock||normal.absoluteSectionTime().frames()!=66727)throw std::runtime_error("programme changed");
 int rejected=0;try{endgame_qualify_subcode_clock(normal,first);}catch(const EndgameBounds&){++rejected;}
 try{endgame_qualify_subcode_clock(first,normal);}catch(const EndgameBounds&){++rejected;}
 try{endgame_qualify_subcode_clock(first,next);}catch(const EndgameBounds&){++rejected;}
 if(rejected!=3)throw std::runtime_error("unsafe timeline transition");
 puts("PASS qualified lead-in MSF, TOC points, CRC/BCD rejection, Q2/Q3, programme and clock transitions");
}
static void repeated_repair_tests() {
 F2SectionCorrection decoder; int next=0;
 for(int i=0;i<5000;++i) {
  const int gap=1+(i/53)%10;
  auto input=section(i, !(i%53>=20 && i%53<20+gap));
  for(int j=0;j<98;++j) {F2Frame f;f.setData(QVector<quint8>(32,quint8(i)));f.setErrorData(QVector<bool>(32,false));input.pushFrame(f);}
  decoder.pushSection(input);
  while(decoder.isReady()) {
   auto output=decoder.popSection();
   if(!output.metadata.isValid() || output.metadata.absoluteSectionTime().frames()!=next ||
      output.frame(0).data()[0]!=quint8(next) || output.frame(97).data()[31]!=quint8(next))
    throw std::runtime_error("repeated repair changed section sequence or payload");
   ++next;
  }
 }
 if(next<4998)throw std::runtime_error("repaired context accumulated");
 puts("PASS 5000 sections: repeated 1..10-section metadata gaps, exact sequence/payload, bounded retained context");
}
int main() {
 repeated_repair_tests();
 subcode_tests();
 leadin_tests();
 int caught=0;
 try {TvaluesToChannel t;t.pushFrame(QByteArray(257,3));} catch(const EndgameBounds &){caught++;}
 try {F2SectionCorrection c;acquire(c);c.pushSection(section(100000));} catch(const EndgameBounds &){caught++;}
 try {F2SectionCorrection c;acquire(c);for(int i=0;i<100;i++)c.pushSection(section(8+i,false));} catch(const EndgameBounds &){caught++;}
 try {F2SectionToF1Section c;c.pushSection(F2Section());} catch(const EndgameBounds &){caught++;}
 if(caught!=4)return 1;
 puts("PASS bounded chunk, timecode gap, invalid-section accumulation and incomplete CIRC input");return 0;
}
