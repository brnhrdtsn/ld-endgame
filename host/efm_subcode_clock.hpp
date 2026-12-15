// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include "section_metadata.h"
#include "endgame_bounds.h"
// Keep partial Q-mode clocks out of an acquired lead-in timeline. A change of
// coordinate system or backwards wrap requires a new epoch, never silent splice.
inline void endgame_qualify_subcode_clock(SectionMetadata &current, const SectionMetadata &previous) {
 if (previous.isValid() && previous.endgame_leadin_clock &&
     (current.qMode()==SectionMetadata::QMode2 || current.qMode()==SectionMetadata::QMode3)) {
  current.setValid(false);
  return;
 }
 if (!current.isValid() || !previous.isValid()) return;
 if (current.endgame_leadin_clock!=previous.endgame_leadin_clock ||
     (current.endgame_leadin_clock && current.absoluteSectionTime()<previous.absoluteSectionTime()))
  throw EndgameBounds((std::string("subcode clock previous=")+std::to_string(previous.absoluteSectionTime().frames())+" leadin="+std::to_string(previous.endgame_leadin_clock)+" current="+std::to_string(current.absoluteSectionTime().frames())+" leadin="+std::to_string(current.endgame_leadin_clock)).c_str(),__LINE__);
}
