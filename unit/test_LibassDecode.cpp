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
#include "../../src/Subtitles/STS.h"
#include "../../src/Subtitles/LibassContext.h"
#include <string>

// External SSA/ASS files for libass used to be read in text mode and recoded
// by libass through libiconv: UTF-8 first, then "CP<n>" from the default
// style's charset. libiconv is gone (#4257), so DecodeSubtitleBytes does the
// recoding with Win32 and also understands UTF-16/UTF-32 BOMs, which libass
// never did. ReadAssFile reads the file in binary mode, so a 0x1A byte (the
// low byte of U+041A in UTF-16LE) no longer ends the file.

namespace
{
    // "A", U+041A, U+1F600 (a surrogate pair in UTF-16)
    const std::string textUtf8 = "A\xD0\x9A\xF0\x9F\x98\x80";
    const std::string bomUtf8 = "\xEF\xBB\xBF";

    std::string Decode(const std::string& bytes, UINT cp, bool* ok = nullptr)
    {
        std::string out = "untouched";
        bool r = DecodeSubtitleBytes(bytes.data(), bytes.size(), cp, out);
        if (ok) {
            *ok = r;
        } else {
            EXPECT_TRUE(r);
        }
        return out;
    }

    bool Rejects(const std::string& bytes)
    {
        std::string out;
        return !DecodeSubtitleBytes(bytes.data(), bytes.size(), 1252, out);
    }

    std::string Bytes(std::initializer_list<int> b)
    {
        std::string s;
        for (int c : b) {
            s.push_back((char)c);
        }
        return s;
    }

    // what the system code page makes of bytes, as UTF-8, so a test holds on
    // any machine
    std::string AcpToUtf8(const std::string& bytes)
    {
        std::wstring w(MultiByteToWideChar(CP_ACP, 0, bytes.data(), (int)bytes.size(), nullptr, 0), L'\0');
        MultiByteToWideChar(CP_ACP, 0, bytes.data(), (int)bytes.size(), &w[0], (int)w.size());
        std::string s(WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), nullptr, 0, nullptr, nullptr), '\0');
        WideCharToMultiByte(CP_UTF8, 0, w.data(), (int)w.size(), &s[0], (int)s.size(), nullptr, nullptr);
        return s;
    }
}

TEST(LibassDecode, Utf8IsKept)
{
    EXPECT_EQ(Decode(textUtf8, 0), textUtf8);
    EXPECT_EQ(Decode(textUtf8, 1251), textUtf8) << "valid UTF-8 wins over the style's charset";
    EXPECT_EQ(Decode(bomUtf8 + textUtf8, 1251), bomUtf8 + textUtf8) << "the BOM stays, libass skips it";
    EXPECT_EQ(Decode("", 1251), "");
}

TEST(LibassDecode, Utf16WithBom)
{
    std::string le = Bytes({ 0xFF, 0xFE, 'A', 0, 0x1A, 0x04, 0x3D, 0xD8, 0x00, 0xDE });
    std::string be = Bytes({ 0xFE, 0xFF, 0, 'A', 0x04, 0x1A, 0xD8, 0x3D, 0xDE, 0x00 });
    EXPECT_EQ(Decode(le, 0), bomUtf8 + textUtf8);
    EXPECT_EQ(Decode(be, 1251), bomUtf8 + textUtf8);
}

TEST(LibassDecode, Utf32WithBom)
{
    std::string le = Bytes({ 0xFF, 0xFE, 0, 0, 'A', 0, 0, 0, 0x1A, 0x04, 0, 0, 0x00, 0xF6, 0x01, 0 });
    std::string be = Bytes({ 0, 0, 0xFE, 0xFF, 0, 0, 0, 'A', 0, 0, 0x04, 0x1A, 0, 0x01, 0xF6, 0x00 });
    EXPECT_EQ(Decode(le, 0), bomUtf8 + textUtf8);
    EXPECT_EQ(Decode(be, 1251), bomUtf8 + textUtf8);
}

TEST(LibassDecode, InvalidUnicodeFailsTheLoad)
{
    EXPECT_TRUE(Rejects(Bytes({ 0xFF, 0xFE, 'A', 0, 'B' }))) << "odd-length UTF-16LE";
    EXPECT_TRUE(Rejects(Bytes({ 0xFE, 0xFF, 0, 'A', 0 }))) << "odd-length UTF-16BE";
    EXPECT_TRUE(Rejects(Bytes({ 0xFF, 0xFE, 0x00, 0xD8, 'A', 0 }))) << "high surrogate without its pair";
    EXPECT_TRUE(Rejects(Bytes({ 0xFE, 0xFF, 0, 'A', 0xDC, 0x00 }))) << "lone low surrogate";
    EXPECT_TRUE(Rejects(Bytes({ 0xFF, 0xFE, 0, 0, 'A', 0, 0 }))) << "UTF-32 size not a multiple of 4";
    EXPECT_TRUE(Rejects(Bytes({ 0xFF, 0xFE, 0, 0, 0x00, 0xD8, 0, 0 }))) << "UTF-32 surrogate";
    EXPECT_TRUE(Rejects(Bytes({ 0, 0, 0xFE, 0xFF, 0, 0x11, 0, 0 }))) << "UTF-32 above U+10FFFF";
}

TEST(LibassDecode, InvalidUtf8UsesTheStyleCodePage)
{
    // "Кот" in Windows-1251 is not valid UTF-8
    std::string cp1251 = "\xCA\xEE\xF2";
    EXPECT_EQ(Decode(cp1251, 1251), "\xD0\x9A\xD0\xBE\xD1\x82");
    EXPECT_EQ(Decode(cp1251, 0), AcpToUtf8(cp1251)) << "code page 0 converts from the system code page";
    EXPECT_NE(Decode(cp1251, 0), cp1251) << "invalid UTF-8 never reaches libass";
}

namespace
{
    const char* assFile =
        "[Script Info]\r\n"
        "ScriptType: v4.00+\r\n\r\n"
        "[V4+ Styles]\r\n"
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\r\n"
        "Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,2,2,10,10,10,1\r\n\r\n"
        "[Events]\r\n"
        "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\r\n"
        "Dialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,%s\r\n"
        "Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,Last\r\n";

    std::wstring AssFileText(const wchar_t* firstLine)
    {
        CStringW s;
        s.Format(CStringW(assFile), firstLine);
        return std::wstring(s);
    }
}

TEST(LibassDecode, ReadsAUtf16FilePastA1AByte)
{
    const wchar_t kot[] = { 0x041A, 0x043E, 0x0442, 0 };
    std::wstring text = std::wstring(1, (wchar_t)0xFEFF) + AssFileText(kot);
    CStringW path = testutil::WriteTemp(L"libass-decode-utf16le.ass", text.data(), text.size() * sizeof(wchar_t));
    ASSERT_EQ(testutil::ReadAll(path)[2], 0x5B) << "BOM, then '['";
    ASSERT_EQ(testutil::ReadAll(path)[text.find(kot) * 2], 0x1A);

    ASS_Library* lib = ass_library_init();
    STSStyle style;
    style.charSet = DEFAULT_CHARSET;
    ASS_Track* track = ReadAssFile(lib, path, style);
    ASSERT_NE(track, nullptr);
    ASSERT_EQ(track->n_events, 2);
    EXPECT_STREQ(track->events[0].Text, "\xD0\x9A\xD0\xBE\xD1\x82");
    EXPECT_STREQ(track->events[1].Text, "Last");
    ass_free_track(track);
    ass_library_done(lib);
}

TEST(LibassDecode, ReadsACodePageFile)
{
    CStringA bytes;
    bytes.Format(assFile, "\xCA\xEE\xF2");
    CStringW path = testutil::WriteTemp(L"libass-decode-cp1251.ass", (LPCSTR)bytes, bytes.GetLength());

    ASS_Library* lib = ass_library_init();
    STSStyle style;
    style.charSet = RUSSIAN_CHARSET;
    ASS_Track* track = ReadAssFile(lib, path, style);
    ASSERT_NE(track, nullptr);
    ASSERT_EQ(track->n_events, 2);
    EXPECT_STREQ(track->events[0].Text, "\xD0\x9A\xD0\xBE\xD1\x82");
    ass_free_track(track);
    ass_library_done(lib);

    // the UTF-16 version of the same file with an unpaired surrogate in it
    std::wstring utf16 = std::wstring(1, (wchar_t)0xFEFF) + AssFileText(L"bad");
    utf16[utf16.find(L"bad")] = 0xD800;
    CStringW bad = testutil::WriteTemp(L"libass-decode-bad.ass", utf16.data(), utf16.size() * sizeof(wchar_t));
    lib = ass_library_init();
    EXPECT_EQ(ReadAssFile(lib, bad, style), nullptr) << "invalid UTF-16 fails the load";
    ass_library_done(lib);
}

TEST(LibassDecode, DefaultCharsetReadsFromTheSystemCodePage)
{
    // DEFAULT_CHARSET is the default style's charset unless the user picks
    // one, and CharSetToCodePage turns it into 0 (CP_ACP). An even number of
    // bytes, so a DBCS system code page cannot pair the last one with '\r'.
    const std::string text = "\xCA\xEE\xF2\xE5";
    CStringA bytes;
    bytes.Format(assFile, text.c_str());
    CStringW path = testutil::WriteTemp(L"libass-decode-acp.ass", (LPCSTR)bytes, bytes.GetLength());

    ASS_Library* lib = ass_library_init();
    STSStyle style;
    style.charSet = DEFAULT_CHARSET;
    ASS_Track* track = ReadAssFile(lib, path, style);
    ASSERT_NE(track, nullptr);
    ASSERT_EQ(track->n_events, 2);
    EXPECT_EQ(std::string(track->events[0].Text), AcpToUtf8(text));
    EXPECT_STREQ(track->events[1].Text, "Last");
    ass_free_track(track);
    ass_library_done(lib);
}
