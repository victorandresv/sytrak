/******************************************************************************/
/* Mednafen - Multi-system Emulator                                           */
/******************************************************************************/
/* CDAccess_CHD.h:
**  CHD (MAME Compressed Hunks of Data) CD image support, using the shared
**  libchdr in <OpenEmu>/CHD.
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

#include "CDAccess.h"

#include <vector>

struct _chd_file;

namespace Mednafen
{

class CDAccess_CHD : public CDAccess
{
 public:

 CDAccess_CHD(VirtualFS* vfs, const std::string& path, bool image_memcache);
 virtual ~CDAccess_CHD();

 virtual void Read_Raw_Sector(uint8 *buf, int32 lba);

 virtual bool Fast_Read_Raw_PW_TSRE(uint8* pwbuf, int32 lba) const noexcept;

 virtual void Read_TOC(CDUtility::TOC *toc);

 private:

 enum TrackFormat { TF_AUDIO, TF_MODE1, TF_MODE1_RAW, TF_MODE2, TF_MODE2_RAW, TF_MODE2_FORM1, TF_MODE2_FORM2 };

 struct Track
 {
  TrackFormat format = TF_AUDIO;
  uint8 control = 0;
  int32 lba = 0;		// LBA of INDEX 01.
  int32 pregap = 0;		// Synthesized (not stored in the CHD) pregap sectors before 'lba'.
  int32 pregap_dv = 0;		// Pregap sectors stored in the CHD, before 'lba'.
  int32 sectors = 0;		// Sectors from 'lba' onward that are stored in the CHD.
  int32 postgap = 0;		// Synthesized postgap sectors.
  uint32 frame0 = 0;		// CHD frame index that holds the sector at 'lba'.
 };

 void Cleanup(void);
 const uint8* GetFrame(uint32 frame);
 int32 MakeSubPQ(int32 lba, uint8* SubPWBuf) const;

 _chd_file* chd = nullptr;
 std::vector<uint8> hunk;
 int32 hunknum = -1;
 uint32 frames_per_hunk = 0;

 Track Tracks[100 + 1];
 int FirstTrack = 0, LastTrack = 0;
 int32 total_sectors = 0;
 uint8 disc_type = CDUtility::DISC_TYPE_CDDA_OR_M1;
 CDUtility::TOC toc;
};

}
