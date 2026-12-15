/* SPDX-License-Identifier: GPL-2.0-only */
#include "endgame_analog_claim.h"
static uint32_t rd(const struct endgame_analog_csr *io,unsigned w)
{ return io->read(io->context,w); }
static bool clean(const struct endgame_analog_csr *io,uint32_t identity)
{
 /* Exact idle/never-active status, no pending flush, no source epoch in flight. */
 return endgame_analog_identity_supported(identity) && rd(io,0)==identity && rd(io,15)==endgame_audio_version(identity) &&
        (identity!=0x31545355U || (rd(io,20)==3U && rd(io,21)==0x10003U)) &&
        rd(io,7)==16384U && rd(io,8)==64U && rd(io,1)==4U &&
        rd(io,12)==0U && rd(io,14)==0U &&
        rd(io,9)==0U && rd(io,10)==0U && rd(io,5)==0U && rd(io,6)==0U;
}
bool endgame_analog_claim_unused(const struct endgame_analog_csr *io)
{
 if(!io || !io->read || !io->write)return false;
 uint32_t identity=rd(io,0);
 if(!clean(io,identity) || rd(io,3) || rd(io,4))
  return false;
 /* Staging is retained across STOP/warm/HPS reset. No START/base/credit write.
  * Consume before a caller could release the hard bridge. Interrupted claims
  * fail closed; each posted write must be flushed by its readback callback. */
 io->write(io->context,3,UINT32_MAX);
 if(rd(io,3)!=UINT32_MAX || !clean(io,identity))return false;
 io->write(io->context,4,UINT32_MAX);
 return rd(io,3)==UINT32_MAX && rd(io,4)==UINT32_MAX && clean(io,identity);
}
