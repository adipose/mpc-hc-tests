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
#include "TestUtil.h"
#include "../../src/Subtitles/RTS.h"
#include <string>

// CRenderedTextSubtitle::SetOverride with "Override default style" or
// "Override all styles" on (#4502). The player calls it again from
// ApplySubtitleRenderingParameters on every window move, with the same player
// style; that must not undo an edit made in right-click > Subtitles > Styles...,
// which writes the Default style with SetDefaultStyle.

using namespace testutil;

namespace
{
    // PlayRes other than 288 high, so the override style is stored scaled
    std::string Ass1080()
    {
        return
            "[Script Info]\r\n"
            "ScriptType: v4.00+\r\n"
            "PlayResX: 1920\r\n"
            "PlayResY: 1080\r\n"
            "\r\n"
            "[V4+ Styles]\r\n"
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\r\n"
            "Style: Default,Arial,60,&H0000FFFF,&H000000FF,&H00FF0000,&H00000000,0,0,0,0,100,100,0,0,1,3,0,2,30,30,30,1\r\n"
            "\r\n"
            "[Events]\r\n"
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\r\n"
            "Dialogue: 0,0:00:01.00,0:00:05.00,Default,,0,0,0,,Line in Default\r\n";
    }

    STSStyle PlayerStyle()
    {
        STSStyle style;
        style.fontName = L"Arial";
        style.fontSize = 18;
        style.marginRect = CRect(10, 10, 10, 20);
        return style;
    }

    void Open(CRenderedTextSubtitle& rts)
    {
        ASSERT_TRUE(rts.Open(CString(WriteTemp(L"rts_style_override.ass", Ass1080())), DEFAULT_CHARSET, _T("test")));
        ASSERT_EQ(CSize(1920, 1080), rts.m_playRes);
    }

    STSStyle Default(CRenderedTextSubtitle& rts)
    {
        STSStyle style;
        EXPECT_TRUE(rts.GetDefaultStyle(style));
        return style;
    }

    // What the Styles dialog does on OK when the Default style was edited
    STSStyle EditDefault(CRenderedTextSubtitle& rts)
    {
        STSStyle edited = Default(rts);
        edited.fontName = L"Courier New";
        edited.fontSize = 123;
        edited.colors[0] = 0x0000FF00;
        rts.m_bUsingPlayerDefaultStyle = false;
        rts.SetDefaultStyle(edited);
        return edited;
    }

    void ExpectScaled(const STSStyle& applied, const STSStyle& source)
    {
        // 1920x1080 against the 384x288 the player style is defined for
        EXPECT_EQ(source.fontName, applied.fontName);
        EXPECT_DOUBLE_EQ(source.fontSize * 1080 / 288.0, applied.fontSize);
        EXPECT_EQ(CRect(50, 38, 50, 75), applied.marginRect);
    }
}

TEST(RtsStyleOverride, DefaultOverrideAppliesScaledPlayerStyle)
{
    CCritSec lock;
    CRenderedTextSubtitle rts(&lock);
    Open(rts);

    rts.SetOverride(true, false, PlayerStyle());
    ExpectScaled(Default(rts), PlayerStyle());
}

TEST(RtsStyleOverride, RepeatedOverrideLeavesStyleAlone)
{
    CCritSec lock;
    CRenderedTextSubtitle rts(&lock);
    Open(rts);

    rts.SetOverride(true, false, PlayerStyle());
    const STSStyle first = Default(rts);
    for (int i = 0; i < 3; i++) {
        rts.SetOverride(true, false, PlayerStyle());
    }
    EXPECT_TRUE(first == Default(rts));
    ExpectScaled(Default(rts), PlayerStyle());
}

TEST(RtsStyleOverride, DefaultOverrideKeepsStylesDialogEdit)
{
    CCritSec lock;
    CRenderedTextSubtitle rts(&lock);
    Open(rts);

    rts.SetOverride(true, false, PlayerStyle());
    const STSStyle edited = EditDefault(rts);

    rts.SetOverride(true, false, PlayerStyle());
    EXPECT_TRUE(edited == Default(rts)) << "font " << CStringA(Default(rts).fontName).GetString() << " size " << Default(rts).fontSize;
}

TEST(RtsStyleOverride, AllOverrideKeepsStylesDialogEdit)
{
    CCritSec lock;
    CRenderedTextSubtitle rts(&lock);
    Open(rts);

    rts.SetOverride(false, true, PlayerStyle());
    const STSStyle edited = EditDefault(rts);

    rts.SetOverride(false, true, PlayerStyle());
    EXPECT_TRUE(edited == Default(rts)) << "font " << CStringA(Default(rts).fontName).GetString() << " size " << Default(rts).fontSize;
}

TEST(RtsStyleOverride, ChangedPlayerStyleReplacesEdit)
{
    CCritSec lock;
    CRenderedTextSubtitle rts(&lock);
    Open(rts);

    rts.SetOverride(true, false, PlayerStyle());
    EditDefault(rts);

    STSStyle changed = PlayerStyle();
    changed.fontName = L"Tahoma";
    changed.fontSize = 24;
    rts.SetOverride(true, false, changed);
    ExpectScaled(Default(rts), changed);
}

TEST(RtsStyleOverride, TurningOverrideOffRestoresScriptDefault)
{
    CCritSec lock;
    CRenderedTextSubtitle rts(&lock);
    Open(rts);
    const STSStyle original = Default(rts);

    rts.SetOverride(true, false, PlayerStyle());
    ASSERT_FALSE(original == Default(rts));

    rts.SetOverride(false, false, PlayerStyle());
    // SetOverride resolves an AUTO relativeTo, to VIDEO for ASS
    STSStyle expected = original;
    rts.UpdateSubRelativeTo(Subtitle::ASS, expected.relativeTo);
    EXPECT_TRUE(expected == Default(rts));
}
