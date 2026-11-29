/*
 * (C) 2026 see Authors.txt
 *
 * This file is part of MPC-HC.
 *
 * MPC-HC is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 3 of the License, or
 * (at your option) any later version.
 *
 * MPC-HC is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 */

#include "stdafx.h"
#include "SubtitleTestUtil.h"
#include <new>

// SAMI <SYNC Start=...> parsing (src/Subtitles/STS.cpp, OpenSami), and
// CSimpleTextSubtitle::event_param, which CSubtitleInputPin reads to choose how
// many fields an ASS/SSA sample has (src/Subtitles/SubtitleInputPin.cpp).

using namespace testutil;

namespace
{
    const uint32_t EVENT_PARAM_STANDARD = 0b101111111011; // OpenSubStationAlpha's default (v3)
    const uint32_t EVENT_PARAM_VAR1     = 0b011111000001; // "Layer, Start, End, Style, Text"

    // Index of the first entry whose text contains needle, or -1.
    int FindEntry(CSimpleTextSubtitle& sts, LPCWSTR needle)
    {
        for (size_t i = 0; i < sts.GetCount(); i++) {
            if (sts[i].str.Find(needle) >= 0) {
                return (int)i;
            }
        }
        return -1;
    }

    // A CSimpleTextSubtitle constructed over memory that already holds `fill`
    // in every 32-bit word, so a member the constructor leaves alone reads as
    // `fill` rather than as whatever the stack happened to hold.
    struct PrefilledSts {
        alignas(CSimpleTextSubtitle) unsigned char buf[sizeof(CSimpleTextSubtitle)];
        CSimpleTextSubtitle* p;
        explicit PrefilledSts(uint32_t fill) {
            for (size_t i = 0; i + sizeof(fill) <= sizeof(buf); i += sizeof(fill)) {
                memcpy(buf + i, &fill, sizeof(fill));
            }
            p = new (buf) CSimpleTextSubtitle();
        }
        ~PrefilledSts() { p->~CSimpleTextSubtitle(); }
    };

    const char* const SSA_HEADER =
        "[Script Info]\n"
        "ScriptType: v4.00+\n"
        "\n"
        "[V4+ Styles]\n"
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n"
        "Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1\n"
        "\n"
        "[Events]\n";
}

TEST(Sami, SyncAtLineStart)
{
    CSimpleTextSubtitle sts;
    ASSERT_TRUE(OpenText(sts, L"plain.smi",
        "<SAMI><BODY>\n"
        "<SYNC Start=1000><P Class=ENCC>first\n"
        "<SYNC Start=2500><P Class=ENCC>second\n"
        "<SYNC Start=4000><P Class=ENCC>&nbsp;\n"
        "</BODY></SAMI>\n"));
    EXPECT_EQ(sts.m_subtitleType, Subtitle::SMI);

    int first = FindEntry(sts, L"first"), second = FindEntry(sts, L"second");
    ASSERT_GE(first, 0);
    ASSERT_GE(second, 0);
    EXPECT_EQ(StartMs(sts, first), 1000);
    EXPECT_EQ(EndMs(sts, first), 2500);
    EXPECT_EQ(StartMs(sts, second), 2500);
    EXPECT_EQ(EndMs(sts, second), 4000);
}

TEST(Sami, QuotedStart)
{
    CSimpleTextSubtitle sts;
    ASSERT_TRUE(OpenText(sts, L"quoted.smi",
        "<SAMI><BODY>\n"
        "  <SYNC Start=\"1500\"><P Class=ENCC>first\n"
        "  <SYNC Start='3000'><P Class=ENCC>&nbsp;\n"
        "</BODY></SAMI>\n"));

    int first = FindEntry(sts, L"first");
    ASSERT_GE(first, 0);
    EXPECT_EQ(StartMs(sts, first), 1500);
    EXPECT_EQ(EndMs(sts, first), 3000);
}

// Markup before the tag on the same line. The scan used to start at a fixed
// column 12, stop on the '>' of the leading <P ...>, and read a time of 0, so
// "first" ended before it started and was dropped, and "second" started at 0.
TEST(Sami, SyncAfterOtherMarkupOnTheLine)
{
    CSimpleTextSubtitle sts;
    ASSERT_TRUE(OpenText(sts, L"inline.smi",
        "<SAMI><BODY>\n"
        "<SYNC Start=1000><P Class=ENCC>first\n"
        "<P Class=ENCC>&nbsp;</P><SYNC Start=2500><P Class=ENCC>second\n"
        "<SYNC Start=4000><P Class=ENCC>&nbsp;\n"
        "</BODY></SAMI>\n"));

    int first = FindEntry(sts, L"first"), second = FindEntry(sts, L"second");
    ASSERT_GE(first, 0);
    ASSERT_GE(second, 0);
    EXPECT_EQ(StartMs(sts, first), 1000);
    EXPECT_EQ(EndMs(sts, first), 2500);
    EXPECT_EQ(StartMs(sts, second), 2500);
    EXPECT_EQ(EndMs(sts, second), 4000);
}

// A run of digits longer than an int holds is cut off, not wrapped negative.
TEST(Sami, LongDigitRunIsClamped)
{
    CSimpleTextSubtitle sts;
    ASSERT_TRUE(OpenText(sts, L"long.smi",
        "<SAMI><BODY>\n"
        "<SYNC Start=1000><P Class=ENCC>first\n"
        "<SYNC Start=99999999999999><P Class=ENCC>&nbsp;\n"
        "</BODY></SAMI>\n"));

    int first = FindEntry(sts, L"first");
    ASSERT_GE(first, 0);
    EXPECT_EQ(StartMs(sts, first), 1000);
    EXPECT_EQ(EndMs(sts, first), 999999999);
}

TEST(SsaEventParam, DefaultConstructedIsStandard)
{
    PrefilledSts sts(EVENT_PARAM_VAR1);
    EXPECT_EQ(sts.p->event_param, EVENT_PARAM_STANDARD);
}

TEST(SsaEventParam, CopyCarriesIt)
{
    CSimpleTextSubtitle src;
    ASSERT_TRUE(OpenText(src, L"var1.ass", std::string(SSA_HEADER) +
        "Format: Layer, Start, End, Style, Text\n"
        "Dialogue: 0,0:00:01.00,0:00:02.00,Default,hello\n"));
    ASSERT_EQ(src.event_param, EVENT_PARAM_VAR1);

    PrefilledSts dst(EVENT_PARAM_STANDARD);
    dst.p->Copy(src);
    EXPECT_EQ(dst.p->event_param, EVENT_PARAM_VAR1);
}

TEST(SsaEventParam, EmptyResetsIt)
{
    CSimpleTextSubtitle sts;
    ASSERT_TRUE(OpenText(sts, L"var1b.ass", std::string(SSA_HEADER) +
        "Format: Layer, Start, End, Style, Text\n"
        "Dialogue: 0,0:00:01.00,0:00:02.00,Default,hello\n"));
    ASSERT_EQ(sts.event_param, EVENT_PARAM_VAR1);

    sts.Empty();
    EXPECT_EQ(sts.event_param, EVENT_PARAM_STANDARD);
}
