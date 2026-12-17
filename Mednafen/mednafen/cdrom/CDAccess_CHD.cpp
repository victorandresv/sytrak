/******************************************************************************/
/* Mednafen - Multi-system Emulator                                           */
/******************************************************************************/
/* CDAccess_CHD.cpp:
**  CHD (MAME Compressed Hunks of Data) CD image support, using the shared
**  libchdr in <OpenEmu>/CHD.
**
**  Mirrors CDAccess_Image: the subchannel P-W data is synthesized from the
**  track layout, and pregap/postgap/lead-out sectors are synthesized.
**  Subcode stored inside the CHD is ignored.
**
** This program is free software; you can redistribute it and/or
** modify it under the terms of the GNU General Public License
** as published by the Free Software Foundation; either version 2
** of the License, or (at your option) any later version.
**
** This program is distributed in the hope that it will be useful,
** but WITHOUT ANY WARRANTY; without even the implied warranty of
** MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
** GNU General Public License for more details.
**
** You should have received a copy of the GNU General Public License
** along with this program; if not, write to the Free Software Foundation, Inc.,
** 51 Franklin Street, Fifth Floor, Boston, MA  02110-1301, USA.
*/

#include <mednafen/mednafen.h>
#include <mednafen/Endian.h>

#include "CDAccess.h"
#include "CDAccess_CHD.h"

#include "chd.h"
#include "cdrom.h"

namespace Mednafen
{

using namespace CDUtility;

CDAccess_CHD::CDAccess_CHD(VirtualFS* vfs, const std::string& path, bool image_memcache)
{
 try
 {
  if(chd_open(path.c_str(), CHD_OPEN_READ, NULL, &chd) != CHDERR_NONE)
   throw MDFN_Error(0, _("Could not open CHD file \"%s\"."), path.c_str());

  const chd_header* head = chd_get_header(chd);

  if(!head || head->hunkbytes == 0 || (head->hunkbytes % CD_FRAME_SIZE) != 0)
   throw MDFN_Error(0, _("\"%s\" is not a CD-ROM CHD file."), path.c_str());

  hunk.resize(head->hunkbytes);
  frames_per_hunk = head->hunkbytes / CD_FRAME_SIZE;

  //
  // Track layout.  Every track is stored as whole 2448-byte frames, padded up to a multiple of CD_TRACK_PADDING frames.
  // A pregap is only stored in the file when its type starts with 'V'; otherwise (and for postgaps) it is synthesized.
  //
  int32 running_lba = -150;
  uint32 chd_frame = 0;
  int num_tracks = 0;

  for(int i = 0; i < 99; i++)
  {
   char meta[256];
   int tracknum = 0, frames = 0, pregap = 0, postgap = 0;
   char type[16] = { 0 }, subtype[16] = { 0 }, pgtype[16] = { 0 }, pgsub[16] = { 0 };

   if(chd_get_metadata(chd, CDROM_TRACK_METADATA2_TAG, i, meta, sizeof(meta), NULL, NULL, NULL) == CHDERR_NONE)
   {
    if(sscanf(meta, CDROM_TRACK_METADATA2_FORMAT, &tracknum, type, subtype, &frames, &pregap, pgtype, pgsub, &postgap) != 8)
     throw MDFN_Error(0, _("Malformed CHD track metadata."));
   }
   else if(chd_get_metadata(chd, CDROM_TRACK_METADATA_TAG, i, meta, sizeof(meta), NULL, NULL, NULL) == CHDERR_NONE)
   {
    if(sscanf(meta, CDROM_TRACK_METADATA_FORMAT, &tracknum, type, subtype, &frames) != 4)
     throw MDFN_Error(0, _("Malformed CHD track metadata."));
   }
   else
    break;

   if(tracknum != i + 1 || frames < 0 || pregap < 0 || postgap < 0)
    throw MDFN_Error(0, _("Invalid CHD track metadata (track %d)."), tracknum);

   Track& t = Tracks[tracknum];

   if(!strcmp(type, "AUDIO"))
    t.format = TF_AUDIO;
   else if(!strcmp(type, "MODE1_RAW"))
    t.format = TF_MODE1_RAW;
   else if(!strcmp(type, "MODE1"))
    t.format = TF_MODE1;
   else if(!strcmp(type, "MODE2_RAW"))
    t.format = TF_MODE2_RAW;
   else if(!strcmp(type, "MODE2") || !strcmp(type, "MODE2_FORM_MIX"))
    t.format = TF_MODE2;
   else if(!strcmp(type, "MODE2_FORM1"))
    t.format = TF_MODE2_FORM1;
   else if(!strcmp(type, "MODE2_FORM2"))
    t.format = TF_MODE2_FORM2;
   else
    throw MDFN_Error(0, _("Unsupported CHD track type \"%s\"."), type);

   t.control = (t.format == TF_AUDIO) ? 0 : SUBQ_CTRLF_DATA;

   if(t.format == TF_MODE2 || t.format == TF_MODE2_RAW || t.format == TF_MODE2_FORM1 || t.format == TF_MODE2_FORM2)
    disc_type = DISC_TYPE_CD_XA;

   const bool pregap_stored = (pgtype[0] == 'V');

   if(i == 0)
   {
    // The first track starts at LBA 0, after the implicit 2 seconds of pregap.  A stored pregap is skipped.
    t.pregap = 150;
    t.pregap_dv = 0;
    t.lba = 0;
   }
   else
   {
    t.pregap = pregap_stored ? 0 : pregap;
    t.pregap_dv = pregap_stored ? pregap : 0;
    t.lba = running_lba + pregap;
   }

   const int32 stored_pregap = pregap_stored ? pregap : 0;

   if(frames < stored_pregap)
    throw MDFN_Error(0, _("Invalid CHD track metadata (track %d)."), tracknum);

   t.sectors = frames - stored_pregap;
   t.postgap = postgap;
   t.frame0 = chd_frame + stored_pregap;

   running_lba = t.lba + t.sectors + t.postgap;
   chd_frame += ((frames + CD_TRACK_PADDING - 1) / CD_TRACK_PADDING) * CD_TRACK_PADDING;

   num_tracks++;
  }

  if(!num_tracks)
   throw MDFN_Error(0, _("No tracks found in CHD file."));

  FirstTrack = 1;
  LastTrack = num_tracks;
  total_sectors = running_lba;

  toc.Clear();
  toc.first_track = FirstTrack;
  toc.last_track = LastTrack;
  toc.disc_type = disc_type;

  for(int i = FirstTrack; i <= LastTrack; i++)
  {
   toc.tracks[i].lba = Tracks[i].lba;
   toc.tracks[i].adr = ADR_CURPOS;
   toc.tracks[i].control = Tracks[i].control;
   toc.tracks[i].valid = true;
  }

  toc.tracks[100].lba = total_sectors;
  toc.tracks[100].adr = ADR_CURPOS;
  toc.tracks[100].control = Tracks[LastTrack].control;
  toc.tracks[100].valid = true;
 }
 catch(...)
 {
  Cleanup();
  throw;
 }
}

CDAccess_CHD::~CDAccess_CHD()
{
 Cleanup();
}

void CDAccess_CHD::Cleanup(void)
{
 if(chd)
 {
  chd_close(chd);
  chd = nullptr;
 }
}

// Returns a pointer to one 2448-byte frame, valid until the next call.
const uint8* CDAccess_CHD::GetFrame(uint32 frame)
{
 const int32 hn = frame / frames_per_hunk;

 if(hn != hunknum)
 {
  hunknum = -1;

  if(chd_read(chd, hn, hunk.data()) != CHDERR_NONE)
   throw MDFN_Error(0, _("Error reading CHD hunk %d."), hn);

  hunknum = hn;
 }

 return hunk.data() + (frame % frames_per_hunk) * CD_FRAME_SIZE;
}

void CDAccess_CHD::Read_Raw_Sector(uint8 *buf, int32 lba)
{
 //
 // Leadout synthesis
 //
 if(lba >= total_sectors)
 {
  uint8 data_synth_mode = (disc_type == DISC_TYPE_CD_XA ? 0x02 : 0x01);

  switch(Tracks[LastTrack].format)
  {
   case TF_AUDIO:
	break;

   case TF_MODE1:
   case TF_MODE1_RAW:
	data_synth_mode = 0x01;
	break;

   default:
	data_synth_mode = 0x02;
	break;
  }

  synth_leadout_sector_lba(data_synth_mode, toc, lba, buf);
  return;
 }

 memset(buf + 2352, 0, 96);
 const int32 track = MakeSubPQ(lba, buf + 2352);
 const Track& ct = Tracks[track];

 //
 // Pregap and postgap that aren't stored in the file
 //
 if(lba < (ct.lba - ct.pregap_dv) || lba >= (ct.lba + ct.sectors))
 {
  const Track* et = &ct;

  if((lba - ct.lba) < -150)
  {
   if((ct.control & SUBQ_CTRLF_DATA) && (FirstTrack < track) && !(Tracks[track - 1].control & SUBQ_CTRLF_DATA))
    et = &Tracks[track - 1];
  }

  memset(buf, 0, 2352);

  switch(et->format)
  {
   case TF_AUDIO:
	break;

   case TF_MODE1:
   case TF_MODE1_RAW:
	encode_mode1_sector(lba + 150, buf);
	break;

   default:
	buf[12 +  6] = 0x20;
	buf[12 + 10] = 0x20;
	encode_mode2_form2_sector(lba + 150, buf);
	break;
  }

  return;
 }

 const uint8* frame = GetFrame(ct.frame0 + (lba - ct.lba));

 switch(ct.format)
 {
  case TF_AUDIO:
	memcpy(buf, frame, 2352);
	Endian_A16_Swap(buf, 588 * 2);	// CHD stores CD audio big-endian.
	break;

  case TF_MODE1:
	memcpy(buf + 12 + 3 + 1, frame, 2048);
	encode_mode1_sector(lba + 150, buf);
	break;

  case TF_MODE1_RAW:
  case TF_MODE2_RAW:
	memcpy(buf, frame, 2352);
	break;

  case TF_MODE2:
	memcpy(buf + 16, frame, 2336);
	encode_mode2_sector(lba + 150, buf);
	break;

  case TF_MODE2_FORM1:
	memcpy(buf + 24, frame, 2048);
	break;

  case TF_MODE2_FORM2:
	memcpy(buf + 24, frame, 2324);
	break;
 }
}

bool CDAccess_CHD::Fast_Read_Raw_PW_TSRE(uint8* pwbuf, int32 lba) const noexcept
{
 if(lba >= total_sectors)
 {
  subpw_synth_leadout_lba(toc, lba, pwbuf);
  return(true);
 }

 memset(pwbuf, 0, 96);

 try
 {
  MakeSubPQ(lba, pwbuf);
 }
 catch(...)
 {
  return(false);
 }

 return(true);
}

//
// Note: this function makes use of the current contents(as in |=) in SubPWBuf.
//
int32 CDAccess_CHD::MakeSubPQ(int32 lba, uint8* SubPWBuf) const
{
 uint8 buf[0xC];
 int32 track;
 uint32 lba_relative;
 uint8 pause_or = 0x00;
 bool track_found = false;

 for(track = FirstTrack; track <= LastTrack; track++)
 {
  if(lba >= (Tracks[track].lba - Tracks[track].pregap_dv - Tracks[track].pregap) && lba < (Tracks[track].lba + Tracks[track].sectors + Tracks[track].postgap))
  {
   track_found = true;
   break;
  }
 }

 if(!track_found)
  throw(MDFN_Error(0, _("Could not find track for sector %u!"), lba));

 const Track& ct = Tracks[track];

 if(lba < ct.lba)
  lba_relative = ct.lba - 1 - lba;
 else
  lba_relative = lba - ct.lba;

 const uint8 adr = 0x1; // Q channel data encodes position
 uint8 control = ct.control;

 // The pause bit (D7 of the interleaved subchannel byte) is set while in pregap or postgap.
 if((lba < ct.lba) || (lba >= ct.lba + ct.sectors))
  pause_or = 0x80;

 // Pregap between an audio track and a following data track is encoded as audio.
 if(((int32)lba - ct.lba) < -150)
 {
  if((ct.control & SUBQ_CTRLF_DATA) && (FirstTrack < track) && !(Tracks[track - 1].control & SUBQ_CTRLF_DATA))
   control = Tracks[track - 1].control;
 }

 memset(buf, 0, 0xC);
 buf[0] = (adr << 0) | (control << 4);
 buf[1] = U8_to_BCD(track);
 buf[2] = U8_to_BCD((lba < ct.lba) ? 0 : 1);	// Index: 0 in the pregap, 1 in the track.

 // Track relative MSF address
 ABA_to_AMSF_BCD(lba_relative, &buf[3], &buf[4], &buf[5]);

 buf[6] = 0;

 // Absolute MSF address
 ABA_to_AMSF_BCD(LBA_to_ABA(lba), &buf[7], &buf[8], &buf[9]);

 subq_generate_checksum(buf);

 for(int i = 0; i < 96; i++)
  SubPWBuf[i] |= (((buf[i >> 3] >> (7 - (i & 0x7))) & 1) ? 0x40 : 0x00) | pause_or;

 return track;
}

void CDAccess_CHD::Read_TOC(TOC *rtoc)
{
 *rtoc = toc;
}

}
